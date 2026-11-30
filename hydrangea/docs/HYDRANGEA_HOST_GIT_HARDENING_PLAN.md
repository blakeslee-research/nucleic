# Host git hardening (slice H3: landing 1 with option R, then landing 2)

**Status 2026-11-26, SECOND AS-BUILT PASS (app round 6l, the 6l correction, package round 10; read this first; it supersedes what the next paragraph says of round 6l, of the placeholder and of "two facts").**
The record is now complete as far as the code goes: section 9 holds **H3-D124 to H3-D243** (H3-D227 with its amendment, H3-D240 to H3-D242 for the app, H3-D228 to H3-D239 and H3-D243 for the package, each as built, with
**BUILT DIFFERENTLY** where a closure audit or a report says so, and the rulings without a number); 3.10 holds the texts that round 6l and its correction changed or added (**M97, M98**, and a note on M69b); 5.10 has the summaries of
round 6l, of the 6l correction with the app side of package round 10, and of package round 10; section 10 closes the limits these rounds close (items 53 and 57 in part, and the others named in its paragraph "Closed by app round 6l, the 6l correction and package round 10") and adds items **73 to 112**, each with who takes it.
**What is merged and what is not (corrected 2026-11-29: landing 1 IS on local `dev`):** rounds 6a to 6h were merged into `dev` on 2026-11-24. **The code of app rounds 6i, 6j, 6k and 6l, of the 6l correction and of package round 10 is written, compiled, tested and reviewed on the session
branch `nucleic/humble-river-wren-of38` and is COMMITTED there as `23408b4440` (code) and `41be963ada` (this documentation), made on 2026-11-26 by the Mac's clock (the owner chose two commits on the session branch: the code exactly as tested, then this documentation). The app lands this branch on LOCAL `dev` by itself each time a turn completes: the first landing, on 2026-11-26, is the squash `206e5cfa77` (after its automatic pre-land commit `f5c6dbf37f`; another session landed on top as `78bd22c48f`), the second, on 2026-11-29, is `9f9694b63f` (after its automatic commit `9a61473a7d`); local `dev` is ahead of `origin/dev` and is NOT pushed. Both landings dropped the same two step-boundary fixtures (`hooks.log`): the landing step deletes a branch-added file whose name its exclusion rules reject, and `.log` is one of those names. The "Landing incident of 2026-11-26 and 2026-11-29" paragraph at the end of section 9 records the real cause, the repair (the fixtures are renamed `hooks.log.txt`, commit `cb25857490` on the session branch), and what else the same rule would drop; the fixtures reach `dev` with the next landing. The code commit holds exactly the frozen state, which is `refs/nucleic-recovery/h3-final-source`, `6abe5ca6e3`, app and package together:
121 files against `HEAD` `ca57f05cb6`, 25,542 insertions and 1,088 deletions; the package part is the aggregate `95c8c080e3ee4232e197dc701c4e9be0ff11c06fa2d95a5beeb51dc0a0c3179d`, no `Package.resolved`.
**The final pass is recorded:** the final proof pass (417 table rows, in two halves: **377 of the 381 rows to run bite**), the run of the whole app suite on the frozen state (6,598 tests in 684 suites, one environmental failure, E33), the five-times runs of the 31 new test files (56 suites, 293 tests, 155 runs of 155 green), the two refs (`h3-final-source` and `h3-int-final-built`, one tree) and what ran on Linux and musl are in the block at the end of section 9, "FINAL PASS OF LANDING 1 (2026-11-26): FIGURES FILLED" (the second pass left that block open; the paragraph on the frozen state above now says that the code is committed on the session branch, as `23408b4440`, and landed on local `dev` by the app's squash `206e5cfa77`, not pushed). **Facts of the code as built that the reader must not miss:**
(1) the carried patch's write-outside hole (A6i-2, HIGH) for the two Unicode-16 letter pairs that the fold of H3-D214 did not close is **CLOSED by round 6l**, by three rules that do not depend on each other: the fold keeps the dotless ı apart
and decomposes the two Todhri letters as the kernel does (H3-D240), so the prefix check of H3-D193 now answers both pairs; behind it, a patch that creates a symbolic link while any listed path holds a byte at or above 0x80 is refused whatever the
fold says (H3-D227, reason `nonascii-link`); and an existing link is refused by the descriptor walk. The last suspected form, a link made from the `index <a>..<b> 120000` line alone, was **refuted by measurement** (git 2.54.0 never creates a link
from it; section 9, H3-D227, and facts F5); the third scan pattern that covers it stays as hardening. (2) The decision of H3-D214 to merge the dotless ı with i is reversed (H3-D240). (3) **One difference between Linux and macOS is a stated limit of this
landing, not fixed:** on Linux a pre-land hook that exits at once but leaves a background program is reported as exited only when that program ends, so `land` is rejected as "timed out" where macOS lands it (section 10, item 82; the measured remedy is
given there).

**Status 2026-11-26, FIRST as-built pass (rounds 6a to 6k; every status paragraph below is older; its sentences about round 6l, about the placeholder "ROUND 6l AND THE FINAL INTEGRATION: TO BE FILLED" and about the "two facts" are SUPERSEDED by the paragraph above, and the rest of it is kept as it was).** This document has had its as-built pass: the decisions **H3-D124 to H3-D226** are in section 9 (after H3-D123, in the
same form, each with its round, with what was built differently from its text marked **BUILT DIFFERENTLY**, and the superseded ones marked), the texts **M36 to M96** and the older texts that rounds 6g to 6k changed are in 3.10 ("Texts as built"),
the summary of each round 6a to 6k with its counts is in 5.10, and the stated limits are in section 10 ("Not closed after round 6k", items 29 to 72). **What is merged and what is not:** rounds 6a to 6h were merged into `dev` on 2026-11-24 (the paragraph
below); **rounds 6i, 6j and 6k are written, compiled, tested and reviewed on the session branch `nucleic/humble-river-wren-of38` and are NOT committed and NOT merged into `dev`** (the supervisor commits with the owner's approval; the state
tested is `refs/nucleic-recovery/h3-6k-suites`, `a6b783ccc3`). **Round 6l (the last fix round of landing 1) and the final integration are not in this record:** a marked place, "ROUND 6l AND THE FINAL INTEGRATION: TO BE FILLED", after H3-D226 in
section 9, lists what goes there (H3-D227, the reversal of the dotless-ı merge, the rebase-state bounds, the hook killed by process group, the final proof-table and whole-suite figures, the final snapshot ref). **Two facts of the code as tested that
the reader must not miss:** two Unicode-16 name pairs are not closed by the fold of H3-D214, so the carried patch's write-outside hole of A6i-2 is open for them until round 6l (section 10, item 53); and the proof table of rounds 6h to 6k has not been run as a
whole on the final state (5.10). The text of the older status paragraphs is kept as it was, and where it says that this document "has NOT had its as-built pass" it is superseded by this paragraph.

**Status 2026-11-24 (every status paragraph below is older and says 'nothing is built'; its statement that the as-built pass is outstanding is SUPERSEDED by the paragraph above).** Landing 1 is built through app round 6h and package round 9 and was merged into `dev` on 2026-11-24 as one
single-parent squash of the branch `nucleic/tidy-coral-lynx-jkxd`. It is **not closed**: four reviews of round 6h and two audits found six critical findings, six high ones from the reviews and more (the platform plan's entry of 2026-11-24 lists them, each
with whether it is older than the landing), and no build for other people should be cut from `dev` before round 6i has landed. Verified: the app through round 6g with its proof table; round 6h compiled with package round 9 and its suites run, **its
proof table not run** (163 rows prepared, two run and both bite, the other 161 moved into round 6i's integration); package round 9 on the Mac (whole package); the whole app suite on round 6h in one process (6,301 tests in 628 suites, one known older failure, XCTest 136 with 0 failures); package round 9 on Linux with glibc (sound, no fix needed). The static musl build of the Linux daemon `nucleicd` is already broken on `dev` and is also broken by one new app file of this landing (`HostGitPlumbingCommit.swift`, a missing import; it fails on any Linux); the fixes are the first item of round 6i.
**This document has NOT had its as-built pass for rounds 6a to 6h:** the decisions H3-D124 to H3-D172, the texts M36 to M55 and the package's decisions of rounds 7 to 9 live in the round plans and reports until that pass is done, and where this document
and a round plan differ, the round plan is later. They are in `/Users/blakeslee/.nucleic/control/nucleic/.git/nucleic-scratch/notes/` (the same names under `.orchestra-notes/` in the worktree, which is git-ignored): `h3-6f-plan.md`, `h3-6g-plan.md`,
`h3-6h-plan.md` (decisions and texts), the reports of rounds 6a to 6e (`h3-round-6a.md`, `h3-round-6b.md`, `h3-round-6c-1.md`, `h3-round-6c-2.md`, `h3-6d-*.md`, `h3-6e-*.md`), the package's `h3-sdk-fix-7-plan.md` and the writers' reports `h3-sdk-fix-8-w*.md`,
`h3-sdk-fix-9-w*.md`, and the integrations `h3-int-6b.md`, `h3-int-6c.md`, `h3-sdk-int-7.md`. **The plan of the next round, 6i** (findings table, decisions H3-D173 to D187, texts, the package's round 10 list, nine writers, about 5 to 5.5 working days) is `h3-6i-plan.md`
there, with part K, the app's own file operations in agent-writable folders, as `h3-6i-partk-plan.md`; the study of the landing after it is `h3-1b-design-draft.md`. Nothing else in this document was changed on 2026-11-24.

Status 2026-11-16: DECIDED, ready for the freeze of landing 1 (after the dispatch check, below). A work breakdown written from an exposure analysis, an independent
verification of it, a design draft and a critic's report on the draft. The supervisor accepted all eight of the critic's
must-change items and its should-change list; section 9 records how each was applied. A second critic then reviewed this plan;
the supervisor accepted its seven must-change items (M1 to M7 of that report) and its eight should-change items (S1 to S8), and
section 9 records where each landed (H3-D31 onward). On 2026-11-16 the owner answered every open question, each at the
recommended option, with the true sizes in front of him (section 8.1): landing 1 is built with option R, the exemption of owner
answer e7 and part K0, before H2. Section 5.9 is the build order of landing 1. The two later questions, h (the app-owned profile for every program-capable git
call) and i (the refusal of the app's `stash push` in a repository whose index holds a submodule), were also answered on 2026-11-16,
each at option a, the recommended option, with the sizes in front of the owner (8.1). Step 0b then followed, and its two questions
(8.4 (2) and (3)) were answered on 2026-11-16 at option a too (8.1): nothing is open for the owner, and landing 1 (53.10
engineer-days at that answer; **54.20** after the dispatch check below, **54.30** after part D0 of H3-D120, 5.7) is next frozen, after the unrelated change P1 is
committed, then built in the waves of 5.9. Not frozen, not built.

**Status after the dispatch check (2026-11-16): nothing is built. The next step is the freeze (wave 0 of 5.9), after the unrelated
change P1 is committed.** A worker read this plan against the tree at `bc51b9825` to prepare dispatch and listed what would trip
the writers: declarations that the decided work had no signature for, a key-list fixture with no owner or path, counts that did not
add up, one by-path write into an agent-writable git directory that no part owned (`excludeNucleicDir`), stale test names from
before "nothing is refused by version", and several smaller contradictions. Every item is settled here, by the supervisor's
decisions H3-D102 to H3-D117 (section 9; the owner may overturn any of them). The largest: **the freeze is now code**: one worker
re-reads every edit region at the dispatch commit and writes every new declaration of section 4 into its final file as compiling
stubs, both packages compile on the Mac, and the stubs are committed before wave 1 (5.9), so no part waits for another part's
declarations. Landing 1 grows from 53.10 to **54.20** engineer-days (45.45 written, 3.75 freeze and integration, 5.0 review;
5.7), landing 2 stays 1.0, and H3 grows from 54.10 to **55.20**. The owner answered 8.4 (3) at 53.10; this growth of 1.10 is
reported to him and does not reopen any answer (H3-D116).

**Status after wave 0 (2026-11-18): the stubs compile and match section 4; three ambiguities settled before wave 1.** H3-D118
fixes which repository hash goes where (the quarantine set by the 16-digit `repositoryKey`, every refusal, log line and message by
the 8-digit `repositoryHash`), H3-D119 the text of every `HostGitRefusal` case (3.10), H3-D120 a new part D0 that fills the two
test traits in wave 1, and H3-D121 records that `AppStore.hostGitNoticeText` is `nonisolated` (the latest supervisor decisions are H3-D118 to H3-D123; H3-D122 makes `HostGitRefusal` a `LocalizedError`, H3-D123 adds `HostGitNotices.log`). Landing 1 grows from 54.20 to
**54.30** engineer-days (45.55 written, 3.75 freeze and integration, 5.0 review; 5.7), H3 from 55.20 to **55.30**; the growth of
0.10 is reported to the owner like H3-D116's.

**Status after step 0b (2026-11-16): step 0b is done, the plan is revised after it, and the owner has answered everything; nothing is
open for him. The next step is the freeze, after the unrelated change P1 is committed (the freeze re-reads edit regions at the
commit it is dispatched from); nothing is built.** Step 0b (5.3) read git's source at v2.39.5 and v2.56.0 and probed git 2.39.5 and 2.56.1 built from source and the image's
2.47.3. It confirmed most of what it was asked (the inert queries, the index refresh, `worktree remove`, `move` and `repair`, the
config parser's escapes, the acceptance of every pin, a partial clone's lazy fetch through `S`, `GIT_OBJECT_DIRECTORY`, the
reftable branch guards) and contradicted the plan in six places, all applied here: (1) chain 23 was not closed for nvrsion's
per-edit commit, which names its paths (`--pathspec-from-file`), the form the nothing-staged check skipped; every app commit now
gets `--allow-empty` from the runner after a pre-check that found something to commit (3.12.4); (2) one `S` per repository mixed
the worktrees' own settings (a merge in a sparse linked worktree wrote files outside its cone), so there is now one `S` per git
directory (3.12.2); (3) a key written with no value (`[rerere] enabled`) read `true` in git and `false` as `S` wrote it, so a
carried entry may now have no value (4.1); (4) many documented keys were in neither key list (its count is withdrawn, H3-D108) and the `*` notation matched less than
it said, so the matcher is defined exactly and the lists are completed, with the keys whose absence changes an honest result
decided one by one (3.12.2); (5) a bare location ran as a non-bare repository in the profile (3.12.2); (6) four by-path removals or
writes of an admin directory were missing from the plan (3.12.4). Landing 1 grows from 47.0 to **52.75** engineer-days, landing 2
stays 1.0, and H3 grows from 48.0 to **53.75** (5.7). The check of that revision then added four open points (10.24 to 10.27); the
supervisor decided all four as recommended on 2026-11-16 (H3-D98 to H3-D101), which adds 0.35 written: landing 1 **53.1**, landing 2
1.0, H3 **54.1** (5.7). Section 9 records the decisions (H3-D86 onward); section 8.4 put two
questions to the owner (the worktree-removal check and the size), both answered on 2026-11-16 at option a (8.1; H3-D90 confirmed, landing 1 at 53.10 and H3 at 54.10), and records one correction of what question i told him, shown to him
the same day; none reopens an answer. The owner's drills gain O27 to O31 for Apple's git (6.3).

**Revision after step 0 (2026-11-16): one owner question, h, answered at option a the same day.** Step 0 (section 5.3) ran before any part was written and
contradicted this plan in six places, all accepted as facts by the supervisor: (1) on git 2.55 and later a repository key such as
`hook.<event>.command` turns the pinned `hook.<event>.enabled=false` into a switch for one hook, so a hook configured under another
name for the same event runs, and git has no other off switch; (2) the turn-end `git diff` forms rewrite the index even with
`GIT_OPTIONAL_LOCKS=0`, and every index write runs `post-index-change`, so a "read" fires a hook; (3) materialisation and safe-move
run git in a folder inside an agent-writable root before the project is recorded, and were not in the pending scope; (4) the rule
was defined for `git` and `gh` only, while the runners also run other programs and fake-git shims; (5) part K0's parser would never
report a split index as such; (6) on git 2.54.x or an unknown version the SDK's 75 hook-firing calls would stop, which the message
did not say. Taken together, (1) and (2) mean that landing 1 as decided would let a hook named in repository config run, with no
user action, on every git from 2.54 on, for every call outside option R's read scopes. This revision makes the plan true again by
running **every** app and SDK git call that can fire a hook against the app-owned git directory that option R built for the
turn-end reads (section 3.12, "the app-owned profile"), so that repository config is never read by such a call on any git version.
That grows landing 1 from 29.5 to 41.5 engineer-days (47.0 after the third review, below) and shrinks landing 2 from 10.0 to 1.0, so it was put to the owner as question
**h** (section 8.3), with the alternatives; the owner answered on 2026-11-16 with option a, which this plan is, and landing 1 may be
dispatched. Section 9 records the supervisor decisions of this revision (H3-D54 onward), and section 5.7 the arithmetic.

This revision's own probes (**V**, 2026-11-16) ran git 2.39.5 and 2.56.1 built from source and the image's 2.47.3 in a scratch
container, on throwaway repositories, with marker programs that only append a word to a log file; section 3.12.5 lists them.

**Third review of the profile (2026-11-16): fixed in place.** Two critics reviewed this revision on real gits (2.39.5, 2.54.1,
2.56.1 and `master` built from source, and 2.47.3). Both found the design right and listed items to fix in place: the first critic
six must-change items (its M1 to M6) and nine should-change items (S1 to S9), the second ten must-change items (its 1 to 10, of
which 1 to 4, 8 and 9 restate the first critic's M1 to M6) and its own should-change items. The supervisor accepted all of them.
The largest: `S/HEAD` becomes a link to `<C>/HEAD` (a placeholder let a linked worktree move the main checkout's branch); a link
among the common directory's children is refused before `S` is built or used, and host `git worktree prune` and
`git worktree repair` are replaced by app-side work through file descriptors (a host prune deleted folders of the user's, and a
host repair wrote a `.git` file into a folder of the user's that made the user's own git run an agent's program); the config replay
writes a copy and installs it through a descriptor; `S/config` is written with git's escaping and read back; the required filter
markers are passed only to verbs that stage or check out; an outside `core.excludesFile` is copied or makes writes unavailable;
only the path forms of `rev-parse` stay inert, and every inert query gets `GIT_NO_LAZY_FETCH=1`. Section 9 records each item's
landing (H3-D68 onward). Landing 1 grows from 41.5 to **47.0** engineer-days and H3 from 42.5 to **48.0** (5.7). One new owner
question followed from the items, **i** (8.3): chain 23 through autoship's `stash` in a repository with a submodule; the owner
answered it on 2026-11-16 with option a, the refusal (M14). A probe of this
pass (2.47.3, below in 3.12.4) found one more divergence: a branch rename from a linked worktree replaces the `S/HEAD` link with a
file, so the profile refuses `branch -m`, which the app never runs.

Written against `nucleic/tidy-coral-lynx-jkxd` at `ea2b3de6e` plus the then uncommitted session-storage stopgaps (H1-0), and
re-checked on 2026-11-16 against `005d82678`, where H1-0 is committed (`0dbe9eb6d`, `d8425c3b9`) together with the storage plan's
relocation fix (`005d82678`, called R1 in that plan; it is not this plan's part R1). Line numbers are those of `005d82678`. They
move, so every region below also names its function, and the function is the authority. H1-0's files (`SessionFileOpen.swift`,
`SessionStorageWorkDirectory.swift`, the archiver, the render index, the Codex and Grok login files) are not edited by H3, and
H3 consumes only `SessionFileOpen.readRegularFile(_:limit:)`, `createExclusive`, `writeNewFile`, `replaceEntry` and
`SessionFileOpen.Identity` from them. Implementers do not build: one builder runs the Mac build
and `make test`, the hydrangea package suites, and the Linux compile in a scratch container. No part needs a container runtime or
a VM for its tests; the owner's drills (section 6.3) are the steps that do.

Behaviour marked **V** below was checked on 2026-11-16 by probes of git 2.39.5 (Debian bookworm, the same series as Apple's git)
in a scratch container, on throwaway repositories with marker programs that only append a word to a log file, or earlier by the
analysis, the verification, the draft's author or the critic with the same method. The second critic probed both 2.39.5 (built from
source) and 2.47.3; this revision's own probes of submodule child processes ran on 2.47.3 only and say so. **S** means read in git's own source or
documentation at the named tag. **C** means read in this repository's code. **U** means not established; the drill or probe that
settles it is named.

## 0. Terms

- **Host**: the Mac (or the Linux or Windows PC) running the app, outside every container. **Host git**: a `git` or `gh` process
  that the app or the Hydrangea SDK starts on the host.
- **Runner**: `NucleicCore.GitRunner` (`Sources/NucleicCore/Git/GitRunner.swift`, the app's) or `HydrangeaCore.GitRunner`
  (`hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift`, the SDK's). Every host git start goes through one of them, through
  three spawn paths each: `run`, `runRedirected` and `runStreamingInput` (`checked`, `runSpliced`, `checkedSpliced` and
  `runPathspecFile` all call `run`).
- **Agent-writable**: inside a read-write mount of some session container. That is all of `ProjectCloner.controlBase`
  (`~/.nucleic/control`, every Control project and its worktrees), the sessions root, the root and worktree base of every
  sandboxed project, and every pointer file inside them.
- **Agent-writable roots**: the canonical paths of all those mounts, computed from the app's own records (projects, the control
  base, the sessions root), never from the file system's contents. Section 3.2 defines the set exactly.
- **Common directory**, written `C`: a repository's shared git directory, normally `<project root>/.git`, holding objects, refs,
  `config`, `hooks` and `info`. **Admin directory**, written `A`: a linked worktree's own git directory, `<C>/worktrees/<name>`,
  holding its `HEAD`, `index`, `config.worktree` and the two pointer files `commondir` and `gitdir`.
- **Pointer files**: `<worktree>/.git` when it is a file (`gitdir: <path>`), `<A>/commondir` (names `C`), and `<A>/gitdir`
  (the back-link, names `<worktree>/.git`). All are agent-writable in every layout.
- **Recorded common directory**: `<canonical project root>/.git` for a project the app knows, taken from the app's project
  records. It is the only `C` host git accepts for a worktree of that project (section 3.5).
- **Pin**: a value the app passes on git's command line (`-c key=value`) or in its environment that beats whatever the
  repository's files say. A pin is race-free: nothing the agent writes changes it.
- **Config check**: the app reading the repository's config files itself, before a git command, and refusing the command unless
  every key is allowed by a closed list (landing 2). It is check-then-run: git reads the files again after the check.
- **Race**: a process left running in the container after the agent's turn rewrites a file between the app's check and git's own
  read of it. One background loop suffices. A check that loses the race has let git run whatever the file named, once, on the
  host, as the user: that is arbitrary code on the Mac, and that program can defeat any later check.
- **User programs**: the values that the user's own **system and global** git config give for keys that name programs (credential
  helpers, `core.sshCommand`, signing programs, the LFS filter commands), from files that lie outside every agent-writable root.
- **Control project**: a repository the app manages under `~/.nucleic/control`; always sandboxed. **Non-Control project**: the
  user's own repository; when sandboxed, its root is mounted read-write into the session's container.
- **Automatic**: needs no user action beyond having the session open.
- **The app-owned profile** (this revision; section 3.12): git started with `GIT_DIR` the real git directory (`T` or `C`),
  `GIT_COMMON_DIR` an app-owned directory `S` whose `config` the app writes (one `S` per git directory from step 0b: the main
  checkout and each linked worktree have their own, 3.12.2), `GIT_CONFIG_NOSYSTEM=1` and `GIT_CONFIG_GLOBAL=<S>/global`,
  so that git reads no repository, system or global config file. Option R's read profile is its first use; from this revision every
  app and SDK git call runs in it except the two kinds below.
- **Inert query**: a call that only reports paths or config, reads no object, and runs no program, fires no hook and writes no
  index on any git version (`rev-parse` in its path and flag forms only, `config` in its read forms only (step 0b: `config --blob`
  reads an object), `worktree list`, `remote` with no subcommand, `-v` or `get-url`); it runs in the plain location of 3.5 with `GIT_NO_LAZY_FETCH=1`, because the app-owned profile would report `S`
  instead of `C` (section 3.3). A `rev-parse` with a revision argument (`HEAD`, `<ref>^{commit}`) reads objects, which in a partial
  clone can start a fetch, so it is profiled (third review, the second critic's item 10).
- **The common directory's children**: the entries `objects`, `refs`, `logs`, `worktrees`, `rr-cache`, `lfs`, `reftable`, `info`,
  `packed-refs`, `shallow`, `HEAD` and `config` directly inside `C`. A link among them is refused (3.5.1 step 5a).
- **Descriptor write**: a change to a file that the app makes relative to an open directory descriptor (`openat`, `renameat`,
  `unlinkat`), with the directory opened `O_DIRECTORY | O_NOFOLLOW` and its identity compared with the location's, so that no link
  and no rename of a parent can redirect it (`HostGitDescriptorFiles`, 4.1).
- **Pass-through executable**: a program run through a runner whose resolved file name is neither `git` (`git.exe`) nor `gh`; it gets
  today's environment and nothing of this plan (section 3.1).

## 1. Purpose and threat model

**Purpose.** Agents run in containers. The container is the product's boundary between the agent and the user's Mac: the agent
may do anything inside it, and the only way across it is the `host_exec` tool, whose every call shows the user an approval
(`NucleicPlatformTools.handleHostExecCall`, never auto-approved). This plan closes two ways across that boundary that need no
approval and that exist in the builds the owner runs today:

1. **Host git in agent-writable repositories (F1).** The containers can write a repository's git metadata: `config`, `hooks`,
   `info/attributes`, the admin directories, the pointer files. The app runs host git in those repositories with no protection,
   so repository config, hooks and attribute-driven filters run programs on the Mac as the user. Some do so with no user action:
   at every turn end (`git status` and `git diff --numstat` in the session worktree), on every agent edit in an nvrsion project
   (the per-edit commit), on the snapshot cadence of an enrolled project, while file locks are reconciled, and at every autoship.
2. **The scratch-container mount (F2).** The `linux_container` tool, which agents call without approval, mounts read-write
   whatever directory an agent-written `.git` file or `commondir` file names (`GitDirResolver.commonDirMount`,
   `NucleicPlatformTools.swift:2577-2580`), and its worktree mount can be swapped for a link before the container is created.
   Either gives an agent a container, running as root, with read-write access to any directory the user owns.

**Who the attacker is.** An agent in any session container, including one that keeps a background process running after its
turn ends. It runs as the host user's uid inside the guest on macOS (virtiofs presents the host owner), so git's ownership check
(`safe.directory`) passes for every file it writes, and file ownership never tells the app who wrote a file.

**Who is exposed today.**

| Who | Why |
|---|---|
| Every containerised session that has a worktree | the turn-end refresh runs host `git status` and `git diff --numstat` in that worktree after every turn (`AppStore.swift:20240-20246` → `refreshDiffStat` → `SessionController.refreshStatus` → `GitWorktreeManager.status(of:)`) |
| Every session in the shared control container, for every Control project | that container mounts all of `~/.nucleic/control` read-write, so one Control session can plant settings in another project's repository that fire in that project's sessions |
| Sessions another member device starts on this Mac | they run in this Mac's `SessionController` with the same containers, the same turn-end refresh and the same `linux_container` tool. The planned guest ("tainted") profile of tenancy T5 removes host and VM tools but, as written, keeps `linux_container` and the turn-end host git, so it would not close F1 or F2 |
| Any paired device, any scope | `fetchDiff` (`HydrangeaMesh/ConnectionHandler.swift:1292-1295`) runs the full host diff on the owner's Mac, which runs `diff.external` and textconv programs |
| `hydrangead` on a node | not exposed in this tree: the daemon runs no host git where it mounts a session (verification §5). Tenancy T7 brings `GitRunner` into the daemon and must bring this plan's rules with it |

**The user's own tools (F3), stated plainly.** For a sandboxed non-Control project the container mounts the user's real repository
root read-write. Config, hooks and attributes an agent plants there also fire in the user's own tools outside the app: a shell
prompt that runs `git status`, an editor's git integration, the user's own commits and pushes from a terminal. Nothing in either
landing of this plan protects those tools; it hardens only the git that Nucleic itself starts. F3 is closed only by a later stage
(section 7, stage G4). Until then, the app tells the user when it refuses or finds something in such a repository (section 3.10).

**The order of work** (the owner's answer to question 0 of 2026-11-16, option 1, section 8.1): the session-storage stopgaps H1-0
(committed on 2026-11-16 in `0dbe9eb6d` and `d8425c3b9`, with the relocation fix in `005d82678`), then **H3 landing 1 with option
R**, then H2 (27 engineer-days in two landings, 20 and 7), then **H3 landing 2** together with the rest of H1, then the approval
sheet **H3-1** (owner answer a, about 2.5 engineer-days), then tenancy T5a, vault V4, T5b. Landing 1 as decided was 29.5
engineer-days and H3 39.5. **With the owner's answer to question h, option a, 2026-11-16** (section 8.3), landing 1 is 47.0 after the
third review's items (41.5 before them) and landing 2 1.0, so H3 is 48.0 (section 5.7); H2 starts about six and a half working days
later than the owner was told. **After step 0b** (2026-11-16) landing 1 is 52.75 and H3 53.75, and H2 starts about nine working
days later than the owner was first told, about three later than at the answer to question h (5.7; 8.4).

**What this plan delivers** (question h answered with option a, 2026-11-16).
- **Landing 1** closes F2 completely. It runs every app and SDK git call that can fire a hook or run a program against the
  app-owned profile (3.12), on every git version the app can meet: no repository config, no hooks directory and no
  `info/attributes` are read, so hooks, configured hooks (chain 12, including the decoy of step 0), filters, merge drivers,
  `lfs.extension.*`, `lfs.customtransfer.*`, URL-scoped cookie files and the post-index-change hook of a "read" (chain 25) are not
  run by app git, with no check-then-run window. The pins of 3.6.1 stay as a second line and to carry the user's own programs.
  Part K0 also stages the app's own commits through a checked copy of the index, which closes a no-user-action copy of any file the
  user can read into a commit that autoship pushes (chain 22). After the third review it also refuses a link among the common
  directory's children and does every write the app makes into an agent-writable git directory (worktree pruning and repair, the
  pointer fix-up, the config replay) through file descriptors, never by a path an agent can redirect (chains 26 to 28). Section 5.2
  lists what stays open, chiefly the ref redirection and the directory swaps of 3.5.4 (data and confidentiality, detected, closed by
  G3 and G5); chain 23 through autoship's `stash` is closed by the refusal of owner question i (answered a, M14), and through
  `commit` (nvrsion's per-edit commit with its paths included, step 0b) by `--allow-empty` after the runner's own pre-check (3.12.4).
- **Option R**, built in landing 1 (owner answers 0 and b), was the app-owned directory for the turn-end reads. "Option R" stays the
  name of the parts that build and use it (R1, R2, R4, R5, and this revision's R6 and R8); its read scopes (part R3) are no longer
  needed, because every call uses it.
- **Projects that were never sandboxed** (owner answer e7) keep their repository-local `core.sshCommand`, `credential.helper`
  entries and signing settings, copied into their app-owned `config`; every other rule applies to them (section 3.6.6).
- **Landing 2** is reduced to the Hydrangea data-source gate for quarantined repositories (part N, 1.0 engineer-day). The
  closed-list config check of 3.9 is not built: under the app-owned profile no call that can run a program reads repository config,
  so the check would guard nothing, and its race (3.9.6) disappears with it. Section 3.9 is kept for the record.

## 2. The findings, as verified

Chains 1 to 7 are the verification's list of chains that need no user action (its §7), in its numbering. Chains 8 onward were
found by the draft's author, the critic, or this revision. "Closes" names where the chain is closed: **L1** landing 1's pins and
rules, **R** option R's parts, which are built in landing 1 (owner answer b, 2026-11-16), **L2** landing 2, and a later stage of
section 7 where nothing in H3 closes it. "(race)" means the closure is a check-then-run config check that one background process
can beat. **P** (this revision) is the app-owned profile of 3.12 applied to every call that can run a program, built in landing 1
if question h is answered as recommended; it holds on every git version, because no repository config is read. Where a row said
"L2 (race)" and now says **P**, landing 2's check is no longer needed for it (section 5.5).

| # | Chain | Trigger | User action? | Key or file that names the program | Closes |
|---|---|---|---|---|---|
| 1 | Turn-end `status`, `ls-files`, `diff --diff-filter=U`, `diff --numstat` run the fsmonitor hook (V) | every turn end, every containerised session with a worktree | none | `core.fsmonitor` in `config`, `config.worktree`, an include, or a git directory a `.git` file points to | L1 (pin) |
| 2 | Turn-end `diff --numstat <base>` and `diff --numstat --no-index` run a clean filter (V) | same turn end, when a matching file is modified or untracked | none | an attribute (`.gitattributes` or `info/attributes`) assigning `filter=<d>`, and `filter.<d>.clean` or `.process` in repository config; `<d>` is chosen by the agent | R, in landing 1 (race-free) |
| 3 | nvrsion per-edit commit: `add -A` and `commit` in the trunk (V) | every agent edit in an nvrsion project (Beta, opt-in) | none | hooks `pre-commit`, `prepare-commit-msg`, `commit-msg`, `post-commit`, `reference-transaction`, `post-index-change`; `filter.<d>.clean`; `trailer.<alias>.cmd` (chain 9); the project's pre-land hook command | hooks from the hooks directory and trailers: L1; configured hooks and filters: P, every git version (was L1 on 2.55+, defeated by step 0's decoy, and L2 (race) for filters); pre-land hook: by design, labelled in landing 1 (owner answer e5, part P) and moved into the container by G2 |
| 4 | Hydrangea snapshots: `status`, `read-tree`/`add -A`/`write-tree` under a scratch index, `update-ref` (V) | snapshot cadence, any repository that is not shallow, partial or LFS, while the node's durability producer runs | none | `core.fsmonitor`; `filter.<d>.clean`; hooks `post-index-change`, `reference-transaction` | fsmonitor and hooks-directory hooks: L1; configured hooks and filters: P in the SDK (part R8), every git version |
| 5 | Lock reconcile: worktree `diff --name-only` and `ls-files` (V) | while a Control session holds file locks, on every lock-state change | none | `core.fsmonitor`; `filter.<d>.clean`; a configured `post-index-change` hook (chain 25) | fsmonitor: L1; filters and configured hooks: R/P, in landing 1 (race-free) |
| 6 | Autoship: `stash`, `checkout`, `merge`/`rebase`, `commit`, `push` | a completed turn with autoship on (default off, Control only) | none once enabled | every commit, checkout, merge and push hook; `filter.<d>.*`; `merge.<d>.driver`; `credential.helper`; `core.sshCommand`; `gpg.*program`; `remote.<r>.receivepack` | hooks-directory hooks, transport and signing programs: L1; configured hooks, filters and merge drivers: P, every git version (were L2, race) |
| 7 | F2: `linux_container create` mounts the directory a `.git` file or `commondir` names, read-write, as root | the agent's own tool call | none (no approval) | `<worktree>/.git`, `<A>/commondir`; also the worktree directory swapped for a link (chain 11) | L1 |
| 8 | `log`, `show` and `%G?` run the signing program on a signed-looking commit (V) | branch picker, history, any `log` | routine | `log.showSignature=true` with a repository `gpg.program` | L1 (pin) |
| 9 | `commit --trailer` runs a trailer command (V) | nvrsion per-edit commit (chain 3) | none | `trailer.<alias>.key` matching a trailer, with `trailer.<alias>.cmd` | L1 (no automatic call passes `--trailer`) |
| 10 | `core.worktree` makes `status` and `add -A` read another directory (V); the same effect from the work tree renamed and replaced by a link during a call (second critic, M3) | snapshots, nvrsion, ship and autoship staging: files from outside the worktree copied into objects the agent can read | none | `core.worktree` (a `-c` pin does not override it; `GIT_WORK_TREE` does, V); for the swap, the work tree directory itself | L1 for `core.worktree`; the rename-and-link form is detected only (3.5.4), and closed by stage G5 |
| 11 | The scratch container's worktree mount is a path inside the parent container's mount, swappable for a link | `linux_container create` | none | the worktree directory itself | L1 |
| 12 | git 2.54 and later run hooks defined in repository config; `core.hooksPath` does not disable them (S, v2.54.0 `hook.c`) | any hook-firing verb run by git 2.54+ (Homebrew, Linux distributions, Git for Windows), and every porcelain `diff` against the work tree (chain 25) | none on chains 3, 4, 6 and 25 | `hook.<name>.command` with `hook.<name>.event`; on 2.55+ also a decoy key `hook.<event>.command` or `hook.<event>.parallel`, which makes git read the pin `hook.<event>.enabled=false` as a switch for one hook named `<event>` (V, step 0, on 2.55.1, 2.56.1 and `master`) | **P**, every git version: no repository config is read. Was "L1 on 2.55+ by the event pin, by refusal on 2.54.x": the decoy defeats the pin, so that closure was false |
| 13 | Windows: `core.unsetEnvVars` strips the pins from git's child processes (S) | an app push on Windows | none with autoship | `core.unsetEnvVars=GIT_CONFIG_PARAMETERS,GIT_ALLOW_PROTOCOL` | L1 (pin); L2 refuses it |
| 14 | A URL-scoped cookie file beats the unscoped pin; host git writes a file the repository names (V). **Third review (the second critic's P1, V on 2.47.3):** an "inert" `rev-parse --verify HEAD^{commit}` in the plain location of a partial clone whose commit object is missing starts a lazy fetch from the promisor the repository names, which reads the same URL-scoped keys | an app fetch or push to a server the agent chose; and with no user action, the app's `rev-parse <revision>` calls (`GitOperationSafety.swift:164`, `WorktreeManager.swift` 384-423 and 889, `AppStore.swift:33851`, about 60 sites in all) | none with autoship; none for the lazy fetch | `http.<url>.cookieFile` with `http.<url>.saveCookies`, `http.<url>.sslKey`, `http.<url>.sslCAInfo`; `extensions.partialClone` and `remote.<r>.promisor` for the lazy fetch | **P**, every git version: the repository's `http.*` keys are not carried into the app-owned `config` (3.12.2), so the scoped keys are never read by a profiled call, and a `rev-parse` with a revision argument is now profiled (3.3); in the plain location every inert query reads no object (step 0b: 0 requests to a promisor on 2.39.5 and 2.56.1 without the variable, V) and gets `GIT_NO_LAZY_FETCH=1` (honoured by 2.45.0 and later and by the maintenance releases from 2.39.4; 3.6.4). (Not by the pins alone: the URL subsection is the agent's choice, 3.6.3.) The effect is a file overwrite with cookie lines, or a client key or CA file of the agent's choosing, not a program run |
| 15 | `git lfs …` runs the repository alias when `git-lfs` is not on git's PATH (V) | the draft's LFS push step | none with autoship | `alias.lfs` | L1 (git-lfs is run by absolute path, never `git lfs`) |
| 16 | A pointer planted before any check sends host git, reads and writes, to another repository (V); so does a link planted at the work tree, at any directory between an agent-writable root and it, or at a Control project's root (second critic, M2) | every automatic call in that worktree | none | `<worktree>/.git` naming another directory; a `commondir` file inside a main `.git`; the work tree, an intermediate directory or a project root replaced by a link | L1 (pointer rule and link-free walk, 3.5.1; snapshot rule, 3.2) |
| 17 | A relative or agent-writable PATH entry makes host git run an agent-written program (V) | any spawn of git itself (POSIX spawns `/usr/bin/env git`), `ssh`, a credential helper or git-lfs | none | the user's PATH containing `./bin`, `node_modules/.bin`, `.`, or an absolute directory inside a sandboxed project | L1 |
| 18 | Agent sets signing data keys: nvrsion and autoship commits are signed with the user's own key over agent-chosen content | every automatic commit | none | `commit.gpgsign`, `tag.gpgsign`, `gpg.format`, `user.signingkey` | L1 (pins) |
| 19 | **New in this revision.** git's ref store ignores `GIT_COMMON_DIR` and follows the `commondir` file of the admin directory (V on 2.39.5; S: `refs/files-backend.c` uses `get_common_dir_noenv` at v2.39.0 and on `master`) | a `commondir` swapped after the app's check, before git opens its refs | none | `<A>/commondir`, or a `commondir` file planted in a main `.git` | not closed by H3 (data only, section 3.5.4); detected after the call; stage G3 |
| 20 | git-lfs, run by git as the LFS filter, reads repository config and runs `lfs.extension.<name>.clean`/`.smudge` (V on git-lfs 3.3) | any automatic `add -A` (chains 3, 4) or checkout of a file the attributes assign to `filter=lfs`, for a user whose global config defines the LFS filter | none | `lfs.extension.<name>.*` in repository config; `<name>` is the agent's choice | **P** (git-lfs, run by git as the filter, reads the app-owned `config`); was L2 (race) for writes and R for the turn-end reads |
| 21 | `git-lfs push`, which landing 1 runs itself because hooks are off (3.11), reads repository config and can run a custom transfer agent | an app push in an LFS repository (automatic with autoship) | none with autoship | `lfs.standalonetransferagent`, `lfs.customtransfer.<name>.path` in repository config | R, in landing 1: part R5 (3.11), race-free; L2 also refuses them |
| 22 | **Second critic, M4.** An index entry whose name leaves the work tree (`../x`) makes `add -A` hash the outside file into objects and `commit` record it (V 2.39.5, 2.47.3; `read-tree` of a tree refuses such names, V). No program runs; any file the user can read reaches objects the agent can read, and a remote the agent chose | ship and autoship staging (`GeneratedOutputGuard.stageAll` on the session worktree's own index); `NvrsionTrunk.recover`'s unscoped `add -A`; `NvrsionTrunk.land`, through a pathspec prefix (3.14) | none with autoship | `<T>/index` or `<C>/index` | L1, part K0 (3.14; owner answer f, 2026-11-16). No later stage would have closed it: every route of G3 leaves the index writable (the agent's own `git add` needs it) |
| 23 | **This revision (V on 2.47.3 only).** `commit`, when it has nothing to commit, starts a child `git status --porcelain=2` inside every populated submodule; that child reads the submodule's own config and runs its clean filter. The fixed pin `diff.ignoreSubmodules=dirty` (a17) stops the child, but a `submodule.<name>.ignore=none` in the repository's config or in `.gitmodules` beats the pin (V) | nvrsion's per-edit commit when an edit changed nothing; any app commit that finds nothing to commit; **autoship's `stash push`** (third review, the first critic's S1, V on 2.39.5 and 2.56.1, through the profile too; `submodule.<name>.active=false` does not stop it) | none | `submodule.<name>.ignore` in `<C>/config` or `<W>/.gitmodules`, plus `filter.<d>.clean` in the submodule's config | L1 for the default (pin a17); the form in `<C>/config`: P (not carried into the app-owned `config`); the form in `.gitmodules`, a work-tree file git reads itself: for `commit`, **closed race-free** in landing 1 by `--allow-empty` on every `commit` the runner spawns, after its own pre-check found something to commit (3.12.4). **Step 0b** found the first form of this closure (`diff --cached --quiet` before a commit with no pathspec) left nvrsion's per-edit commit open: it names its paths with `--pathspec-from-file`, and with nothing to commit it ran the submodule's clean filter through the profile (V, 2.39.5 and 2.56.1); for `stash push`, closed race-free when the checked index holds no gitlink (`160000`) entry, and **open, or refused, by owner question i** when it holds one. The child reads the submodule's own config, which no profile reaches |
| 24 | **Second critic, M5.** `merge-tree` runs merge drivers (V) | launch recovery of an interrupted squash (`GitOperationJournal.landed`), stash-application prediction (`predictApplication`) | none at launch | an attribute assigning `merge=<d>` (`.gitattributes` or `<C>/info/attributes`) and `merge.<d>.driver` | **P**, every git version: `merge.<d>.driver` is not carried and `info/attributes` is not read (V, this revision: a repository merge driver did not run for `merge` on 2.39.5, 2.47.3, 2.56.1) |
| 25 | **Step 0, this revision.** A "read" fires a hook: porcelain `diff` against the work tree (the turn-end `diff --numstat <base> --` and `diff --name-only --diff-filter=U`, the lock reconcile's `diff --name-only`, the full diff) refreshes and rewrites `<GIT_DIR>/index` through `index.lock` even with `GIT_OPTIONAL_LOCKS=0`, and every index write runs `post-index-change` (V on 2.39.5 and 2.56.1 for the write; the hook ran on 2.54.1, and on 2.55.1, 2.56.1 and `master` with the decoy key of chain 12) | every turn end, every lock-state change, every full diff | none | a configured `post-index-change` hook in repository config | **P** (and R for the turn-end reads), every git version: V, step 0, no marker in the app-owned profile on any version. The index write itself stays: it is what the user's own git does, and it is data (3.3) |
| 26 | **Third review (the first critic's M2; V on 2.39.5 and 2.56.1).** A link among the common directory's children is followed by git, persistently: with `<C>/objects`, `<C>/refs` and `<C>/logs` replaced by links, a pinned `add` and `commit` wrote loose objects, `refs/heads/main` and its reflog into the link's target; with `<C>/worktrees` a link to a folder holding `docs/` and `photos/`, a pinned `git worktree prune`, plain and through the profile, **deleted both folders recursively**. The links of `S` point at exactly these names, and neither 3.5.4's check nor `S`'s own link check looked at `C`'s children. Exists today too | objects, refs and reflogs: every write; deletion: the app's `worktree prune` (`WorktreeManager.swift` 1812, 1937, 1985; `NvrsionTrunk.swift:118`; `ProjectRelocator.swift:314`; SDK `HydrangeaNodeLanes.swift:9192`, `HydrangeaLaneAdoption.swift:254`, `LaneWorktree.swift` 86, 176, 203), run by orphan scans, trunk checks and lane clean-up | none | `<C>/worktrees`, `<C>/objects`, `<C>/refs`, `<C>/logs` (and the other children) replaced by links | L1: step 5a of 3.5.1 refuses a link among the children before `S` is built or used, and the after-call check compares their identities; no host `worktree prune` runs at all: the app removes the one admin directory it means through descriptor writes (3.12.4). A swap during a call stays as 3.5.4's directory swap (detected) |
| 27 | **Third review (the first critic's M3; V on 2.39.5 and 2.56.1).** `git worktree repair` with an agent-written admin directory whose `gitdir` names another folder writes a `.git` file there naming the agent's admin directory; the user's own plain `git status` anywhere below that folder then ran the repository's `core.fsmonitor` (V, 2.56.1), and every shell prompt that runs git does the same. This revision's pointer fix-up had the same shape (it read agent-written `gitdir` files and installed by path with `rename(2)`) | safe-move's repair (`ProjectRelocator.repairGit`, one user action); the fix-up after every `worktree` subcommand (none) | none for the fix-up | `<C>/worktrees/<n>/gitdir`; a parent folder swapped for a link between the read and the rename | L1: no host `worktree repair` runs; the fix-up and the relocator's repair write only the `.git` of a path the app passed, through descriptor writes (3.12.4). The user's own `worktree repair` stays outside H3 (F3) |
| 28 | **Third review (the first critic's M4; V on 2.39.5 and 2.56.1).** The config replay ran `git config --file <C>/config`; git's lock file follows a linked `config`, so the replay wrote into the link's target (the user's `~/.gitconfig`, or another repository's config), and every repository of the user's gained the agent's remote URL | every app `push -u`, `remote add`/`set-url`, `branch --track`, materialisation | none with autoship | `<C>/config` swapped for a link during the call | L1: the replay edits an app-owned copy and installs it under git's `config.lock` through a descriptor of `C`, only after the after-call identity check passed (3.12.4) |
| 29 | **Third review (the first critic's M5; V on 2.54.1).** The profile dropped a repository `core.excludesFile` naming a file outside the repository, so `add -A` staged and committed a file the user ignores only through it (`secret.txt`), and autoship pushed it. A dropped `core.attributesFile` gave different blobs. No program runs; a file the user meant to keep out reaches a remote the agent chose | ship, autoship and nvrsion staging | none with autoship | the repository's own `core.excludesFile` or `core.attributesFile` | L1: a file outside every agent-writable root is copied into `S` like the user's global one; a file inside another agent-writable root makes the staging verbs unavailable in that repository (M11's variant, 3.12.2) |
| 30 | **Third review (the first critic's groundwork G1.3, S2; V on `master` only).** `extensions.objectStorage=files://<path>` in repository config moves the whole object store; `add` wrote loose objects outside the repository. git 2.56.1 refuses such a repository; a git above the ceiling honours it | every located call on a git above the ceiling | none | `extensions.objectStorage` | L1: `GIT_OBJECT_DIRECTORY=<C>/objects` is a locked key of every located call (3.6.4), and git ignores the extension's path when it is set (V); the profile does not carry the key, so a profiled call refuses it (M11). Step 0b: the variable does not break a push to a local repository (git clears it for the transport child) or a relative `objects/info/alternates` entry (V, 2.39.5 and 2.56.1) |
| R1 | Full diff runs `diff.external`, textconv, clean filters; with `diff.submodule=diff` in the repository's config it also starts a child `git diff` inside a submodule that honours the submodule's own `diff.<d>.command` (second critic, M1, V) | `fetchDiff` from any paired device; the diagnostic report (its nvrsion form `NvrsionTrunk.sessionDiff` too) | routine, not necessarily at the Mac | `diff.external`, `diff.<d>.textconv`, `diff.<d>.command`, `filter.<d>.*`; `diff.submodule` with the submodule's `diff.<d>.command` | L1 (flags; pin a15 for the submodule child); clean filters and configured hooks: R/P, in landing 1 (race-free) |
| R2 | New chat: `worktree add` runs `post-checkout`, smudge filters | starting a chat | routine | hooks; `filter.<d>.smudge`/`.process`; planted by any earlier session that could write that repository | hooks-directory hooks: L1; configured hooks and filters: P, every git version (were L2, race). `worktree add` through the profile needs the pointer fix-up of 3.12.4 on git before 2.48 (V) |
| R3 | Ship, push, open PR | explicit | yes | as chain 6, plus the target repository's hooks for a push to a folder remote | L1 (hooks off, transport allow-list) and P; owner answer a: never in H3, per-project approval later in H3-1 |
| R4 | "Convert to control" clones the project's own root, a local folder | explicit | yes | the local (`file`) transport | L1 allows it at that one call (3.7) |

Two notes on scope.
- **What the app runs by design.** Build and Run run the project's build files on the Mac by an explicit click, and nvrsion's
  pre-land hook runs the user's configured command on every land. Both run agent-written code on purpose; they are not in
  scope. Owner answer e5 (2026-11-16): the pre-land hook is labelled in landing 1 (part P) and moves into the container with G2.
- **Windows and Linux hosts.** The same rules apply. Windows behaviour is unproven by any test in this plan (every marker test
  is `#if !os(Windows)`), and Git for Windows' owner check for files written through WSL is unverified.

## 3. The rules

### 3.1 How host git is started

One rule decides how every host git process starts. The app's copy is `HostGitHardening` (internal to `NucleicCore`); the SDK's
copy is `package enum HostGitHardening` in `HydrangeaCore` (section 4.2). The root package consumes `hydrangea` as a separate
package, so `package` symbols are not visible across, and sharing one copy would need a new `public` type in the SDK; H3 adds none
(H3-D1). A behavioural parity test keeps the two copies identical except for the differences listed in section 4.3.

**Order inside the app runner's new private `prepareSpawn`** (called by all three spawn paths in place of today's environment
prelude):

1. `withCredentials` runs first, exactly as today, on the caller's own arguments and environment. The Managed Git splice decides
   from the **unhardened** argv: its "already provisioned" test looks for `GIT_CONFIG_COUNT` in the caller's environment and for
   `user.signingkey=` or `commit.gpgsign=` in the arguments (`GitCredentialPolicy.resolve`), so the rule never delivers its pins
   through `GIT_CONFIG_COUNT` for git (H3-D2).
2. The executable is resolved to an absolute path and its version is known (3.4). A `gh` executable gets the environment part
   only (step 7). **Any other executable is passed through** (step 0's item 4; H3-D58): when the runner's executable, resolved as
   today, has a file name other than `git` or `git.exe` (and `gh` or `gh.exe`), steps 3 to 9 do not apply; the runner spawns it with
   today's environment prelude and today's argument ceiling, exactly as before H3. That covers the test suites' `sleep`, `sh`,
   `echo`, `pgrep`, `tee`, `tail`, `flock` and `ssh-keygen` (about 43 tests in 10 files) and the fake-git shims, whose names are
   `fake-git-<uuid>`, `git-shim-*.sh` and the like (6 files); none of them gets pins, a location, a version probe or a profile, so a
   shim that dispatches on `$1` and one that sleeps on every call keep working. Production code constructs a runner only with
   `git` (the default) or `gh` (step 0: `WorktreeManager.swift:1228`, `GhCLITokenBridge.swift:105`); test
   `productRunnersAreGitOrGh` (part D) reads every `GitRunner(executable:` in `Sources/` and `hydrangea/Sources/` and fails on any
   other literal, so a new production program cannot slip through as pass-through.
3. The location is resolved (3.5). A refusal throws `HostGitRefusal` before anything is spawned, except that a read-class call
   with no repository inside an agent-writable root returns a failed result instead (3.5.1 step 7). A location whose repository is
   quarantined is refused here too (3.10).
4. **The profile** (parts C, R2 and R6, landing 1; this revision replaces option R's read scopes): `HostGitHardening.profileKind(of:hasLocation:)`
   (3.3) picks one of three. An **inert query** runs in the plain location of step 3. A call **with no location** (`clone`, `init`,
   `version`, `ls-remote <url>`, a bundle outside any repository) runs with no repository and with the app-owned global file
   (`GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=<dataRoot>/host-git/global`, 3.12.2). **Every other call** runs in the app-owned
   profile: `GIT_COMMON_DIR` is replaced by the `S` of the location's git directory (3.12; one per git directory from step 0b). When `S` cannot be built or used, the call is refused before
   spawn (`HostGitRefusal.profileUnavailable`, message M11, LOG13 `fallback`); it never falls back to the plain location (H3-D56).
   Owner answer e7: when the location's common directory is in the trust snapshot's exempt set (3.6.6), the request carries
   `keepsRepositoryPrograms = true`, and `S/config` also carries the repository's ssh, credential and signing keys. **Third
   review:** for a profiled call the runner also refuses before spawn, each with its own reason, a verb the profile cannot run
   faithfully (`branch -m|-M|--move`, the shallow-writing flags; 3.12.4), a staging verb in a repository whose own excludes or
   attributes file lies in another agent-writable folder (3.12.2), a work-tree-writing verb in a partial clone whose missing objects
   could not be fetched under the profile's rules (3.12.4), and, by the owner's answer to question i (a), autoship's `stash
   push` when the index holds a gitlink (3.12.4); and it adds the required filter markers as `-c filter.<d>.required=true` to the
   argv of the verbs that stage or check out only (3.12.2). **Step 0b:** it also refuses `worktree remove` without `--force` and the
   `commit` forms the app does not use (3.12.4), and for every other `commit` it runs the pre-check of 3.12.4 and, when that found
   something to commit, adds `--allow-empty` after the verb (3.6.2); when it found nothing, it returns status 1 and git's text
   without spawning `commit`.
5. Landing 2's config check (3.9) is not built (H3-D57); this step is empty.
6. The final argv is
   `[pins, in the order of 3.6.1] + [the caller's leading global options, including the splice's -c flags] + [verb] + [inserted
   verb flags, 3.6.2] + [the rest of the caller's arguments]`.
   git reads command-line config after every file and after `GIT_CONFIG_COUNT`, and for a single-valued key the last value
   wins, so the caller's own `-c` flags (`core.quotePath=false`, the snapshotter's `commit.gpgsign=false`, Managed Git's signing
   flags) still beat the pins. Callers are app code; nothing an agent writes reaches this position.
7. The environment is the inherited environment minus the deny list, plus the rule's environment, plus the caller's environment
   (after the splice), and then the **locked keys** set again so that no caller can loosen them (3.6.4). For `gh`, the pins of
   3.6.1 are delivered as `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n`, so `gh`'s own git children get them, in
   this order: the caller's own entries, then the pins (rows a to d), then the caller's entries for pinned or reset keys again
   (row e), which keeps the same precedence as the git path; the splice never applies to `gh`, so there is no conflict. For an
   exempt location (owner answer e7) the rows 3.6.6 names are left out here too.
8. The process is spawned with the absolute executable as `executableURL`, never through `/usr/bin/env`.
9. After the process exits, every call that ran in the app-owned profile re-checks the location's identities (3.5.4), the
   common directory's children included (step 5a) (an inert query writes nothing and is not re-checked). **Only when that check
   passed** (third review, the second critic's item 4) does the runner apply the profile's two after-steps (3.12.4): the **config
   replay**, which copies into the repository's own `config` any carried key the command changed in `S/config` (`push -u`,
   `branch --track`, `remote add|set-url|rename|remove`, `worktree add -b` with a tracking start point, and from step 0b
   `branch -d|-D` and a `checkout` or `switch` that may create a tracking branch), by editing an app-owned copy and installing it through a descriptor of `C` under
   git's `config.lock`; and the **pointer fix-up**, which after `worktree add <path>` or `worktree move <old> <new>` rewrites the
   `.git` file of the one path the app passed, when it names `<S>/worktrees/<name>`, to name `<C>/worktrees/<name>` (git before
   2.48 writes the path through `S`, V), through a descriptor of that path. (After `move` it finds nothing to rewrite: git keeps the
   pointer naming `<C>/worktrees/<name>`, step 0b, V on 2.39.5, 2.47.3 and 2.56.1; the app runs no `worktree move`.) A failed check skips both, logs LOG18 `replay=lost`,
   clears the journal entry of 3.12.4, and quarantines the repository as 3.10 says.

The diagnostic `command` string that the runners build from the caller's `args` stays unhardened, so error text and logs neither
grow nor show pinned values. `GitRunner.maxArguments` (line 147) becomes `maxSpawnArguments - 1 - HostGitHardening.maxPrefixCount`
with `maxPrefixCount = 384` (fixed pins about 66 arguments with rows a15 to a17, hook switches 48, helpers and caller entries at most 48, signing and LFS
26, landing 2's empty pins at most 128, verb flags 6, with margin), so `runSpliced` batches still fit under the 4096 ceiling. The
128 reserved for landing 2's empty pins is kept as margin although landing 2's check is not built; the third review's row g (the
required markers on staging verbs, at most 16 names, 32 arguments) uses part of it, so `maxPrefixCount` stays 384. `maxArguments` is the batching
budget of git calls; a pass-through executable is still checked against the hard ceiling `maxSpawnArguments` (4096) itself, as
today. The five exact-boundary tests of `SpawnArgumentLimitTests` (step 0's kind E) assert `maxArguments == maxSpawnArguments - 1`
today; part D rewrites them to name the two constants instead of a number (H3-D58).

The SDK runner's three preludes call the SDK copy's `prepare` with the same order, minus step 1 (the SDK has no credential splice)
and step 5. Step 4 is the SDK's own copy of the profile (part R8, 3.12.7): the SDK builds its `S` under a root the app hands it
through the existing public `searchEnvironmentAugmenter` (section 4.3), and refuses a call that would need the profile when it
cannot build one. Pass-through executables (step 2) are passed through by the SDK runner too.

### 3.2 Recorded repositories and agent-writable roots

The rules need two facts that only the app's records can give, never the file system: which common directories belong to
projects, and which directories some container can write. `HostGitTrust` (section 4.1) holds them as one immutable snapshot:

- **Recorded common directories**: `GitWorktreeManager.canonical(project.rootPath) + "/.git"` for every project the app knows,
  archived ones included.
- **Agent-writable roots**, each canonical: `ProjectCloner.controlBase`; the sessions root
  (`NucleicPaths.storageLocations.sessions`); and, for every project whose `effectiveSandbox != nil` (every Control project's is;
  the property is `ProjectSandbox?`, `Project.swift:1664`), `project.rootPath` and `project.resolvedWorktreeBase`.
- **Exempt common directories** (owner answer e7, 2026-11-16; H3-D49): the recorded common directory of every project that was
  never sandboxed, defined in 3.6.6. A project in this set gets every rule except the rows of 3.6.6 that would replace its
  repository-local ssh command, credential helpers and signing settings.

**How the snapshot canonicalises (second critic, M2).** `GitWorktreeManager.canonical` resolves every link in a path, so a Control
project folder that an agent replaced by a link inside the control base would be recorded as its target. The snapshot therefore
resolves each project path with the **bounded resolution** of 3.5.1 step 3 instead: the control base and the sessions root are
resolved with `realpath` (each is a mount root, which no container can rename from inside); a project path that lies inside one of
them, or inside another project's root, is resolved component by component, following a link only while the prefix built so far is
outside every agent-writable root, and `lstat` must show every component below the enclosing root to be a real directory. A
project whose path has a link below an enclosing root (a Control project folder replaced inside the control base) is left out of
both sets, so every call into it is refused by 3.5.1, and the snapshot logs LOG2 with reason `rootIsLink`. A project path outside
every other root is resolved in full, as today: links above it belong to the user (a `~/code` that points at another volume).

**Who publishes, and in which scope (second critic, S3).** `HostGitTrust.current` is the **union** of one snapshot per publisher: an
`AppStore` publishes its own, keyed by the store and held weakly, whenever its `projects` list changes (its `didSet`, which runs for
every assignment outside `init`, including `loadProjects()`); a store that has been deallocated drops out at the next read, so
`AppStore` needs no `deinit`. In the app there is one `AppStore`, so the
union is its snapshot; in the test process, one test's store never drops another test's projects. A task-local
`HostGitTrust.$override`, when set, wins over the union; runner and resolver tests set it instead of publishing. Launch recovery
(`recoverInterruptedGitOperations`, which reads projects from the database before `loadProjects()` may have run) merges the projects it
loaded into its store's snapshot. Until the first publish the set holds the control base and the sessions root only, so a call
inside a project root that is not yet recorded is refused rather than run unprotected.

**Repositories the app is creating (second critic, M6; extended by step 0).** Five flows run git inside an agent-writable root before their project is
recorded, and landing 1 as first written would refuse them (a sixth is at the end of this paragraph; the last two, materialisation and safe-move, were found by step 0 and are set out after it): creating a new Control project (`ProjectCloner.initRepo` from
`createProject(name:parentDir:nucleicControl:initGitRepo:)`, `AppStore.swift:6533`, before `saveProject`), cloning a new Control
project from a URL (`detectDefaultBranch` in `addClonedProject` at `AppStore.swift:6445`, before `saveProject`; the clone itself needs
no location), and "Convert to control" (`adoptUpstreamRemote` and `detectDefaultBranch` after the clone in `runCloneIntoControl`,
8420-8427). Without a fix the first fails with "Couldn't initialize a git repo", the
second registers a `master` repository as `main` (the probe's error is swallowed), and the third keeps the user's local folder as
`origin` because `remote set-url` is refused and its error swallowed (`try?`). These calls run inside a **pending scope**:

```swift
@TaskLocal static var pending: String?   // on HostGitTrust: a canonical root whose <root>/.git counts as recorded while set
```

Inside `HostGitTrust.$pending.withValue(<canonical destination>)`, steps 4 and 5 of 3.5.1 accept `<pending>/.git` as a recorded
common directory; every structural check, the link-free walk, the pins, the flags and the profile are unchanged, and only that one
common directory gains trust (its own linked worktrees pass step 4 against it as against any recorded one; H3-D60). The calls it covers, and no others: in `createProject`,
the `initRepo` call (its `git init` needs no location; its `config user.name`, `config user.email` and seed `commit` do); in
`addClonedProject`, the `detectDefaultBranch` call; in `runCloneIntoControl`, `adoptUpstreamRemote` and `detectDefaultBranch`; and,
from this revision, the materialisation probe and safe-move's repair and verify (below). The
clones themselves need no location (3.5.1 step 2), so no scope; "Convert to control"'s clone keeps its local-clone policy, set
inside its `Task.detached` closure because a detached task inherits no task-local (3.7). The root is
`GitWorktreeManager.canonical(destination)`, taken once the folder exists. **Why an agent cannot ride on it.** The destination is a path the app
chose a moment earlier with `ProjectCloner.uniqueDestination`, which returns a name that did not exist; no project is recorded for it,
so no session, worktree or container exists for it yet, and no container is created for it until `saveProject` and `loadProjects()`
have run, after the scope ends. The shared control container does mount the whole control base, so an agent there can write into the
new folder during the scope; what it can plant is what it could plant one second later in a recorded Control project, which the pins
and the location rule already treat as hostile. The scope adds trust in a pointer only for that one new folder, and only for the
seconds the scope lasts. The fourth flow, which the second critic named third, a first session in a sandboxed folder that is not a repository yet
(`WorktreeManager.create`), needs no scope: its project is recorded, so `<root>/.git` is already in the recorded set once `git init`
(which needs no location) has made it; what it needs is that the probe `rev-parse --show-toplevel` before the `init` keeps its
meaning, which 3.5.1 step 7 now gives it. Step 0 of landing 1 listed every app-runner call that runs in a directory inside an
agent-writable root before its project is recorded (its section 3.1); two were not covered, and are now:

- **Materialisation** (`materializeHydrangeaProject(...)`, `AppStore.swift` 6832 onward). After the promoted folder is renamed into
  place, the app probes it with `GitRunner().run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: finalPath)`
  (7021-7022) before the project row is saved. `resolveMaterializationDestination` (7224) puts `finalPath` inside the control base,
  an agent-writable root, so without a scope the probe is refused with `pointerMismatch` (a refusal that is not `noRepository`
  throws), and every materialisation fails with "Couldn't verify the promoted project". The probe is wrapped in
  `HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(finalPath))`. The SDK's own materialisation calls in the staging
  folder need no scope: the SDK applies the structural rule (3.5.3).
- **Safe-move** (`runMove(_:project:oldRoot:newRoot:log:)`, the body of `moveProject(_:toParent:)`, 8458 onward). After the copy, the
  app runs `relocator.repairGit(newRoot:worktreePaths:)` (`worktree repair` and `worktree prune`; part R7 replaces both with
  `HostGitWorktreeAdmin.repair`, 3.12.4) and `relocator.verify(...)`
  (`rev-parse`, `worktree list`, `status` in each worktree) at `newRoot` (8567-8568), before `saveProject` (8586). That works when the
  destination's parent lies outside every agent-writable root and is refused when it lies inside one (a move into
  `~/.nucleic/control`, or into another sandboxed project's folder). Both calls are wrapped in
  `HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(newRoot))`.

For safe-move the scope must also cover the moved project's linked worktrees, which `verify` enters. So the scope is stated
exactly (H3-D60): inside it, `<pending>/.git` counts as a recorded common directory, which by 3.5.1 step 4 also accepts a linked
worktree whose pointers pass the structural checks and name that directory; a call whose location's common directory is anything
else is unaffected. The earlier sentence "a subdirectory or a worktree of it is not covered" is replaced by this one; test
`pendingScopeAcceptsOnlyItsRoot` becomes `pendingScopeAcceptsItsRootAndItsWorktreesOnly`.

**Why an agent cannot ride on these two scopes either.** For materialisation, `finalPath` is a name
`resolveMaterializationDestination` chose a moment earlier that did not exist, under the materialisation lease; no project is
recorded for it, so no session, worktree or container exists for it until the row is saved, after the scope ends. For safe-move,
the project's sessions are stopped before the copy (`stopSessions`), and `newRoot` is the folder the copy just created, not yet
recorded. In both cases the shared control container (or the container of the project whose folder holds the destination) can write
into the new folder during the scope, and what it can plant is what it could plant one second later in the recorded project, which
the pins, the location rule and the profile already treat as hostile; the scope adds trust in a pointer for one new folder, for the
seconds the call lasts. These regions are in `AppStore.swift` and stay part J's; J is the file's only writer (5.3).

The snapshot is used by: the location rule (3.5), the PATH filter (3.4), the provenance of user programs (3.6.5), and the mount
rule (3.8). A project whose sandbox is off is not in the agent-writable roots, because no container mounts it; its agent already
runs on the host. Planted settings persist if its sandbox was on earlier; the pins apply to every call regardless.

### 3.3 Classes of calls

Classification is by **verb**, inside the runner, so no call site declares a class and a new call site is protected by default.
The verb is found by `GitCredentialPolicy.subcommand(of:)`, which already skips global options; a flag-only `remote` (`remote -v`,
`GitRemotes.swift:131`) counts as `remote` with no subcommand.

**What the class decides, after this revision.** As first written (the table directly below, kept for the record), the class
decided safety: reads ran with the pins only, and hook-firing calls were refused on git 2.54.x and an unknown version. Step 0 showed
that this does not hold: a pinned event switch can be defeated on 2.55 and later (chain 12), and a porcelain `diff` writes the index
and fires `post-index-change` (chain 25). With the app-owned profile for every call that can run anything (3.12), safety no longer
depends on the class: no such call reads repository config on any git version, so whether a call writes the index or fires a hook
event, no repository-named program runs. The class now decides only **where** a call runs (step 4 of 3.1), whether the after-call
check runs, and which verb flags it gets.

| Class (this revision) | Verbs | Where it runs |
|---|---|---|
| **Inert query** (a closed list) | `rev-parse` **only in its path and flag forms** (third review, the second critic's item 10): every argument is one of `--git-dir`, `--git-common-dir`, `--absolute-git-dir`, `--show-toplevel`, `--show-prefix`, `--show-cdup`, `--show-object-format`, `--git-path <name>`, `--is-inside-work-tree`, `--is-inside-git-dir`, `--is-bare-repository`, `--is-shallow-repository`, `--path-format=absolute\|relative`, `--local-env-vars`, `--shared-index-path`; a `rev-parse` with any other argument (a revision such as `HEAD`, `<ref>^{commit}`, `--abbrev-ref HEAD`, `--verify <rev>`) is **profiled**; `config` **only in its read forms** (step 0b): a call whose action is `--get`, `--get-all`, `--get-regexp`, `--get-urlmatch`, `--list`/`-l` or a single key name with no value, with none of `--blob`, `--edit`/`-e` or `--file`/`-f`; every other `config` form (a set form, `--blob`, `--edit`) is **profiled**. The app runs no `git config` set form anywhere (C, step 0b at `8518b99e8`; `ProjectCloner.initRepo`'s `config user.name` and `config user.email` are reads, as 3.12.4 says); a set form in the plain location would write `<C>/config` by path, the hazard of chain 28, and in the profile it writes `S/config` and is replayed like any config-writing call. `config --blob=<rev>:<path>` reads an object (step 0b, V: two requests to the promisor of a partial clone on 2.39.5 and 2.56.1 without `GIT_NO_LAZY_FETCH`), so it is not inert: profiled, its lazy fetch reads only `S`'s keys, as for any profiled object read (H3-D73); the app does not use it (C); `worktree list`; `remote` with no subcommand, `-v` or `get-url`. Not `version`: it is a no-location call (next row; dispatch check, H3-D111) | the plain location of 3.5 with every pin and `GIT_NO_LAZY_FETCH=1`, because the profile would answer with `S`: `rev-parse --git-common-dir` printed `S`, and `worktree list` listed `S` as the main worktree (V, 2.39.5 and 2.56.1). They read repository config and run nothing: with hooks, configured hooks and decoy keys for every event, `core.fsmonitor`, a filter and a merge driver in `<C>/config` and attributes assigning them, none ran a marker on 2.39.5, 2.47.3 or 2.56.1 (V, this revision); none takes `index.lock`. They read no object, so none can start a partial clone's lazy fetch, which would read the repository's URL-scoped `http.*` keys (chain 14; the second critic's P1: a peeling `rev-parse` in the plain location sent two requests to the promisor, and none with `GIT_NO_LAZY_FETCH=1`, V on 2.47.3). `GIT_NO_LAZY_FETCH` is a second line on git 2.45.0 and later and on the maintenance releases from 2.39.4 (2024-05; step 0b, S in `promisor-remote.c` at 2.39.4 and 2.39.5, V on 2.39.5: 0 requests with it set); 2.39.3 and older ignore it, and the list's reading no object is what holds there. **Step 0b settled it** (S0-11): `builtin/rev-parse.c` and `builtin/config.c` contain no run-command or hook call and no index lock or write at v2.39.5 or v2.56.0, `worktree list` only abbreviates object ids, and `remote` with no subcommand, `-v` or `get-url` reads config only (S); every inert form of this row, run in the plain location of a `blob:none` partial clone with no blobs and **without** `GIT_NO_LAZY_FETCH`, sent **no** request to a local promisor that logged requests, on 2.39.5 and 2.56.1, and the path forms sent none in a `tree:0` sparse-index clone (V; a `cat-file -p` control sent two). No after-call check |
| **No location** | `clone`, `init`, `version` (3.5.1 step 2 never gives it a location, wherever it runs; H3-D111), `ls-remote <url>`, and any call outside every agent-writable root with no repository (3.5.1 step 7) | no repository; the app-owned global file in place of the user's system and global config (3.12.2); every pin |
| **Profiled** (everything else, every unknown verb included) | the former read class (`status`, `diff`, `ls-files`, `log`, …), the former hook-firing class (`commit`, `merge`, `merge-tree`, `stash`, `checkout`, `worktree add`, `update-ref`, …) and the network class | the app-owned profile (3.12); refused when the profile is unavailable; after-call check; config replay and pointer fix-up (3.12.4) |

The **network subset** keeps the transport rules: `clone`, `fetch`, `pull`, `push`, `ls-remote`, `remote update`, `submodule` get
3.7's rules and the `--upload-pack`/`--receive-pack` flags. `fetch` and `push` run in the profile, which carries the remotes' URL and
refspec keys and the user's own network data keys (3.12.2).

**Which calls can write the index** (step 0's item 2, gone through with its call-site tables: app 147 read sites and 73
hook-firing, SDK 75 and 75). The earlier statement that the index is read-only for reads under `GIT_OPTIONAL_LOCKS=0` (3.12.3's
table as first written) was false; it is corrected there.

| Kind of call (where the app makes it) | Refreshes or writes `<GIT_DIR>/index`? | What the plan does |
|---|---|---|
| porcelain `diff` against the work tree: the turn-end `diff --numstat <base> --` and `diff --name-only --diff-filter=U` (`WorktreeManager.status(of:)`), the lock reconcile's `diff --name-only` (`unmergedFiles`, `shippableFiles`), the full `diff <base> --` (`diff(of:_:)`), and the porcelain diffs outside those functions (`NvrsionTrunk`, `AppStore` paths, the SDK) | **yes**: it takes `index.lock` and rewrites the index when stat data is stale, whatever `GIT_OPTIONAL_LOCKS` says, and the write runs `post-index-change` (V, step 0, 2.39.5 and 2.56.1; chain 25) | profiled, so no configured hook exists to run (V, step 0: no marker in the profile on any version). The write itself stays, as with the user's own git. Part K0 retries its own `index.lock` for up to two seconds (3.14), because such a refresh can hold the lock for a moment |
| `status --porcelain=v2` (turn end, snapshots, verify) | refreshes in memory; writes only when it takes the lock opportunistically, which `GIT_OPTIONAL_LOCKS=0` stops (V, step 0: nothing written) | profiled |
| `diff --cached`, `diff <tree> <tree>`, `diff-tree`, `log -p`, `show`, `diff --no-index` | no work-tree comparison, so no refresh (S: `builtin/diff.c` refreshes only after a work-tree comparison; `--no-index` has no index; step 0b confirms, S0-12) | profiled |
| `diff-files`, `diff-index` (plumbing) | no (V, step 0) | profiled. Converting the turn-end diffs to them would avoid the write but change their output (porcelain `diff` applies `diff.renames`, plumbing does not), so they are not converted (H3-D59) |
| `ls-files`, `ls-tree`, `rev-list`, `log` without a patch, `cat-file`, `merge-base`, `for-each-ref`, `show-ref`, `symbolic-ref`, `name-rev`, `count-objects`, `check-ignore`, `check-attr`, `blame`, `grep`, `hash-object` without `-w`, `interpret-trailers`, `commit-tree` | no (`ls-files` V, step 0; the others read the index or no index) | profiled |
| `add`, `commit`, `stash`, `merge`, `rebase`, `cherry-pick`, `checkout`, `switch`, `reset`, `read-tree`, `apply --index`, `rm --cached`, `update-index`, `worktree add`, `describe --dirty` (not used by the app) | **yes**, by design | profiled; the app's commits go through part K0's checked copy (3.14) |
| `rev-parse` path and flag forms, `config` read forms, `worktree list`, `remote` read forms | no (S, step 0b) | inert query, plain location |
| `config` set forms, `--blob`, `--edit` | no index; `--blob` reads an object | profiled (step 0b) |
| `rev-parse` with a revision argument | no | profiled (third review) |

**What moving `rev-parse <revision>` into the profile changes at the call sites** (third review; C, read at `f21ac7ec7`). About 60
sites, none edited: they get the profile through the runner. The ones that run with no user action: `GitOperationSafety.swift:164`
(`HEAD^{commit}`, the safety probe before every guarded operation), `WorktreeManager.swift` 384-423 (pinned and base commits when a
chat starts) and 889-893 (integration), `AppStore.swift:33851` (a candidate's `^{commit}`), `AppStore.swift:28933` and `29352`
(`rev-parse HEAD`), `SessionController.swift:4112`, `AppStore+Resuscitation.swift:36`, `NvrsionTrunk.swift` 120, 187, 510, 584,
657, 699, 786, 846, 867, 916 and 1086, `GitOperationJournal.swift` (12 sites, launch recovery), `GitPromotionSafety.swift` 155 and
718, and in the SDK `HydrangeaNodeLanes.swift` 4249 and 9614, the snapshotter, restore, materialisation, lock fence and
convergence. What changes for them: they read config from `S` (the carried keys give the same answer for every revision form,
`core.abbrev` and `core.warnambiguousrefs` included), they pass the after-call identity check (3.5.4), they are refused when the
profile is unavailable (M11) or the repository is quarantined, and in a partial clone a missing object is fetched through `S`, which
carries `extensions.partialclone` and the promisor remote but none of the repository's `http.*` keys. The path and flag forms
(`--git-common-dir`, `--show-toplevel`, `--show-object-format`, `--git-dir` in reclaim) stay inert, so materialisation's probe,
`WorktreeManager.create`'s probe, K0's object-format probe and the relocator's `--show-toplevel` keep answering with `C`.

`merge-tree`'s two callers (launch recovery, stash prediction) run in the profile like everything else: a repository merge driver
is not carried into `S/config`, so it does not run (chain 24), and on git 2.54.x or an unknown version they are no longer refused.

The classes as first written, for the record (superseded by the table above, H3-D55):

| Class | Verbs | What it decided |
|---|---|---|
| **Read** (a closed list) | `status`, `diff`, `diff-files`, `diff-index`, `diff-tree`, `ls-files`, `ls-tree`, `rev-parse`, `rev-list`, `log`, `show`, `cat-file`, `merge-base`, `for-each-ref`, `show-ref`, `symbolic-ref` without a new value, `name-rev`, `describe`, `blame`, `grep`, `check-ignore`, `check-attr`, `count-objects`, `var`, `version`, `config` with `--get`, `--get-all`, `--get-regexp`, `--list` or `--show-origin`, `remote` with no subcommand or `get-url`, `worktree list`, `branch` with `--list`, `--show-current`, `--contains`, `--merged` or `--no-merged`, `tag` with `-l`/`--list`, `interpret-trailers`, `commit-tree`, `hash-object` without `-w`. A read verb carrying `--textconv`, `--filters` or `--ext-diff` is hook-firing | under the pins they fire no hook and run no program named by a fixed key (V for the common ones; commit-tree V). Clean filters still run (`status`, `diff`, `hash-object`; chain 2) outside option R's read scopes (3.12), until landing 2. Allowed on git 2.54.x. Run with the app-owned read location inside a read scope. In landing 2, not strict above the ceiling (owner answer g) |
| **Hook-firing** | everything not in the read list, including every unknown verb (fail closed), and `merge-tree`, which runs merge drivers (second critic, M5, V; chain 24) | may fire a hook, run a merge driver, or write the index or refs. Refused on git 2.54.x and on a git whose version is unknown (3.4). Re-checked after exit (3.5.4) |
| **Network** (a subset of hook-firing, plus `ls-remote`) | `clone`, `fetch`, `pull`, `push`, `ls-remote`, `remote update`, `submodule` | transport rules (3.7); `--upload-pack`/`--receive-pack` flags; landing 2 adds the URL-scoped checks |

`fetch` is hook-firing (it fires `reference-transaction` when it updates refs). `ls-remote` contacts a remote but writes nothing.
Step 0 also found the first-written classes over-approximate: SDK `bundle create|verify`, `index-pack`, `pack-objects`,
`check-ref-format`, `write-tree`, `config` get-forms, `remote add|set-url|remove|rename` and `worktree lock|unlock|prune` fire no
hook but were hook-firing, so on 2.54.x or an unknown version the SDK's snapshots, restores, transfers, convergence and
materialisation would all have stopped (75 SDK sites; item 6). Under this revision nothing is refused by version (3.4).

### 3.4 The git executable, its version, and PATH

**Which program runs.** Today the app runner spawns `/usr/bin/env git` on POSIX with the app's own environment
(`resolvedSpawnTarget`, `AgentProcessHost.swift:158-179`), so `env` searches the app's inherited `PATH`, entries relative to the
working directory included; the SDK runner searches its augmented search environment, in which an empty or relative entry is
resolved against the working directory (`HydrangeaCore.GitRunner.pointAtExecutable`, lines 69-125). With the working directory
inside a worktree, a relative entry such as `node_modules/.bin` runs an agent-written `git` (chain 17). From landing 1:

- The **search path** keeps the source each runner uses today (the app: the inherited `PATH`, which on a Finder launch finds
  Apple's `/usr/bin/git`; the SDK: its augmented search environment, which usually finds Homebrew's git first), so neither runner
  changes which git a user gets. Two different gits in one app is today's behaviour, recorded as open point 10.2.
- From that path the rule keeps only **absolute** entries that are **not inside an agent-writable root**, in order, without
  duplicates.
- `git` is resolved to the first executable regular file in those entries; `realpath` of the result must also lie outside every
  agent-writable root. The runner spawns that absolute path. Not found: today's `GitError.spawnFailed` text.
- The child's `PATH` is set to the same filtered list, so git's own children (`ssh`, credential helpers, `git-remote-https`,
  git-lfs as a filter) are found the same way. git puts its own exec-path first for its dashed commands, as today.
- On Windows the same filter is applied to the `path` handed to `windowsResolveExecutable`.

**Which git the app runs today** (this revision, C, read at `f21ac7ec7`; it decides what any version rule means in practice):

| Host and launch | App runner (`NucleicCore.GitRunner`) | SDK runner (`HydrangeaCore.GitRunner`) |
|---|---|---|
| Mac, launched from Finder, the Dock or Spotlight | `pointAtExecutable` computes `LoginShellPATH.augment(...)` but `resolvedSpawnTarget` ignores the path on POSIX and spawns `/usr/bin/env git` with the child's environment, which is the app's inherited one (`GitRunner.swift:262-276`); launchd's `PATH` is `/usr/bin:/bin:/usr/sbin:/sbin`, so `env` finds `/usr/bin/git`, Apple's shim, which runs the git of the selected developer directory | `searchEnvironmentAugmenter` is set at `AppStore.swift:4447` to `LoginShellPATH.augment`, which puts the login shell's `PATH` first (`$SHELL -ilc`, `LoginShellPATH.swift`), then the inherited entries, then well-known directories (`/opt/homebrew/bin`, `/usr/local/bin`, …). A user whose shell puts Homebrew first gets Homebrew's git; without one, `/usr/bin/git`. The comment at `AppStore.swift:4445` ("both run the same binary on a GUI launch") is not true on POSIX: open point 10.2 stands |
| Mac, launched from a shell | the shell's `PATH`: usually Homebrew's git first | as above |
| Windows | `windowsResolveExecutable` over the augmented `PATH` (the registry's `Path`, then `%ProgramFiles%\Git\cmd`): Git for Windows as installed. `docs/WINDOWS_PORT.md` (D8, §4) plans a bundled, pinned MinGit; no code in the tree locates one yet | the same search |
| Linux | `/usr/bin/env git`: the distribution's git (Debian 13: 2.47; Ubuntu 24.04: 2.43; Fedora and Arch: current releases) | the same, through the augmenter |
| `hydrangead` on a node | — (no app runner) | the SDK runner without an augmenter: the daemon's own `PATH` |

**What version Apple's git has.** The app requires macOS 27.0 (`Package.swift:628`, `platforms: [.macOS("27.0"), …]`), so the
developer tools behind `/usr/bin/git` are those for macOS 27 (the Command Line Tools or Xcode of that release). Which git version
they carry **is not established** here: nothing in the repository records a `git version` from a Mac, and this session cannot run
one. The earlier notes' "2.39" is the series of the developer tools for macOS 14 and 15 (Apple Git-146 and -154) and is carried
forward from the draft without a source for macOS 27; the author's recollection, not verified, is that Apple moved to a 2.50 series
in 2025. Drill O0 (6.3) records it. The consequence matters for design (i) of 5.8: if Apple's git for macOS 27 is 2.54 or later,
"prefer Apple's git" gives no git older than 2.54 on any supported Mac.

**What the plan does about which git runs.** `HostGitExecutables` keeps each runner's search (H3-D21), filters it (above), and
resolves Apple's shim to the real program (below). It does **not** choose a git by version: with the app-owned profile, every
version is treated the same (H3-D54), so no git has to be preferred or refused.

**The version.** `HostGitExecutables` (section 4.1) runs `<absolute git> version` once per executable identity: the `realpath`,
device, inode, size and modification time of the resolved file. Every spawn `stat`s the resolved file (one system call) and
probes again only when that identity changed, so a Homebrew upgrade is seen at the next call, without a timer. The probe runs with
the locked environment, `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`, and its working directory set to an app-owned
empty directory (`<NSTemporaryDirectory()>/nucleic-hostgit-empty`, created mode 0700), so no repository is involved. The output
`git version 2.39.5 (Apple Git-154)`, `git version 2.47.1.windows.1` and the like is parsed to major, minor and patch. **An unknown
version** (output that does not parse, or a probe that fails) gives `version == nil`. As first written that refused hook-firing
calls (second critic, S1); under the app-owned profile it refuses nothing and only logs LOG1 `version=unknown` (H3-D54): no git
version reads a hook definition from a file the profile does not name. The probe has a 10-second timeout (step 0: a shim that
sleeps on every call would otherwise hang it; such shims are pass-through now anyway). Each new identity logs LOG1 (section 3.13).

**Apple's `/usr/bin/git` (S1).** On macOS `/usr/bin/git` is a shim that runs the git of the selected developer directory, and the
shim's own file does not change when `xcode-select -s`, a Command Line Tools update or an Xcode update changes the git behind it, so
the shim's identity cannot key the version. When the resolved `git` is `/usr/bin/git` on macOS, `HostGitExecutables` resolves the
real program once with `/usr/bin/xcrun --find git` (absolute path, locked environment, the empty working directory above; the
inherited `DEVELOPER_DIR`, if any, is passed through because it is what the shim would honour) and spawns that path directly, for
example `/Library/Developer/CommandLineTools/usr/bin/git` or `<Xcode>/Contents/Developer/usr/bin/git`. Apple's git is built to find
its own exec-path relative to itself, so it runs the same as through the shim. The real program's identity is then `stat`ed at every
spawn as above, so an update of the Command Line Tools or of Xcode, which replaces that file, is seen at the next call. The
selection itself is re-read when it can change: the target of the link `/var/db/xcode_select_link` (one `readlink` per spawn, which
`xcode-select -s` rewrites) and `DEVELOPER_DIR` (fixed for the life of the process) together key the `xcrun` result, and a change
re-runs `xcrun --find git`. If `xcrun` fails (no developer tools installed), the runner reports today's spawn failure; `/usr/bin/git`
would have shown the same installer prompt. Whether `/var/db/xcode_select_link` is the selection on every supported macOS is U;
drill O1 records `xcrun --find git` and LOG1's path before and after an `xcode-select -s`.

**What the version decides** (S: `hook.c` and `Documentation/config/hook.adoc` at v2.53.0 to v2.56.0 and `master`; V: step 0's
builds of 2.39.5, 2.47.3, 2.53.0, 2.54.1, 2.55.1, 2.56.1 and `master`). The third column is this revision's rule; the fourth is what
was first written, kept so the record shows what step 0 overturned.

| git | Hooks from repository config | What the rule does (this revision) | As first written |
|---|---|---|---|
| up to 2.53.x | do not exist | nothing by version: the profile reads no repository config; `core.hooksPath` pin for the hooks directory | `core.hooksPath` pin only |
| 2.54.x | `hook.<name>.command` with `hook.<name>.event`; the only off switch is `hook.<name>.enabled`, per name, and the agent picks the name | nothing by version: there is no repository `hook.*` key in the profile to switch off | hook-firing verbs refused (M7) |
| 2.55.x, 2.56.x, `master` | as 2.54, plus `hook.<event>.enabled`. **Step 0:** a name with `.enabled=false` acts as an event switch only when it is not also a "friendly name", and any `hook.<event>.command` or `hook.<event>.parallel` key in repository config makes it one, so the pinned `hook.<event>.enabled=false` then switches off one non-existent hook and every other configured hook for the event runs (V on 2.55.1, 2.56.1, `master`; S: `hook.c` v2.55.0 lines 322-336 and 373-385). git has no other off switch (no environment variable; configured hooks ignore `core.hooksPath`) | nothing by version; the pins of row b stay as a second line for the no-location calls, whose app-owned global file holds no `hook.*` either | pin `hook.<event>.enabled=false` for every event; claimed that "a repository value cannot re-enable it", which is true and beside the point: the decoy does not re-enable it, it redefines it |
| unknown (did not parse) | unknown | LOG1 only | hook-firing verbs refused (M7) |
| newer than 2.56.x (the **ceiling**) | as 2.56, perhaps with new events (`master` adds `receive-report`, step 0) | LOG1 `ceiling=above`; a new git could read a new file from the admin directory that names a program, which no profile can foresee, so the release that raises the ceiling re-reads git's documentation for files read from `GIT_DIR` and `GIT_COMMON_DIR` (open point 10.3) | same pins; strict config check in landing 2 for hook-firing calls (owner answer g) |

A repository key `hook.<known-event>.event` makes git 2.55 and later stop with a fatal error (V, step 0); in the profile that key is
never read, so the denial of service the first version noted is gone too.

The events pinned, from githooks(5) at v2.56.0 (step 0 of landing 1 re-reads the page and freezes the list): `applypatch-msg`,
`pre-applypatch`, `post-applypatch`, `pre-commit`, `pre-merge-commit`, `prepare-commit-msg`, `commit-msg`, `post-commit`,
`pre-rebase`, `post-checkout`, `post-merge`, `pre-push`, `pre-receive`, `update`, `proc-receive`, `post-receive`, `post-update`,
`reference-transaction`, `push-to-checkout`, `pre-auto-gc`, `post-rewrite`, `sendemail-validate`, `fsmonitor-watchman`,
`post-index-change`.

The event list stays frozen in `HostGitHardening.hookEvents` for pin row b and for the tests; step 0 confirmed it at v2.56.0
(S0-1).

**What the user sees.** Nothing about the version. Log line LOG1 records the version and kind of each git in use. Message M7 is
withdrawn under the recommended answer to question h; under its alternative b (5.8, design (i)) it returns in the form given in
3.10, naming everything that stops.

### 3.5 Where host git looks: the pointer rule

#### 3.5.1 The rule

For every call (every class), the runner resolves a **location** from the working directory before spawning, with no git
process, and passes it to git explicitly as `GIT_DIR`, `GIT_COMMON_DIR` and `GIT_WORK_TREE`. git then reads no `.git` file and no
`core.worktree` (V: with a planted `.git` file naming another repository, explicit `GIT_DIR`, `GIT_COMMON_DIR` and
`GIT_WORK_TREE` showed this repository's history). Steps (`HostGitLocationResolver.resolve`, section 4.1):

1. A caller that passes `--git-dir`, `--work-tree`, `-C` or `GIT_DIR` itself (today only the reclaim `rev-parse` at
   `WorktreeManager.swift:1674`, from `GitOperationSafety.registeredAdminDirectory`) has those values checked by steps 3 to 5 as if
   they had been found; they are not trusted as given.
2. `clone`, `init` and `version` need no location. `ls-remote` with a URL argument needs none.
3. **The link-free walk** (second critic, M2). Let `L` be `cwd` made absolute and standardised lexically (no `.`, `..` or empty
   components). The resolver builds the canonical path `P` of `L` component by component from `/`. For each component it
   `lstat`s the prefix built so far plus that component. While that prefix is **outside every agent-writable root**, a link is
   followed (its target is resolved the same way, at most 32 links in all, as the kernel allows), because nothing there is
   agent-writable: `/var` on macOS, a user's `~/code` that points at another volume. Once the prefix equals or lies inside an
   agent-writable root `Q`, every further component must be a real directory (`lstat`, never followed); a link, or anything that
   is not a directory, refuses `pointerMismatch`. The agent-writable roots are the trust snapshot's (3.2), which come from the app's
   records only, never from the file system's contents; "inside" compares whole components. The result `P` equals `realpath(cwd)`
   when no link lies below a root. From `P` the resolver walks up to the nearest directory `W` (`P` included) that has an entry
   named `.git` (`lstat`, so a link is seen as a link). Inside an agent-writable root the walk **stops at the outermost
   agent-writable root `Q` that contains `P`** (`Q` itself is examined): nothing above `Q` can belong to a repository the agent
   may use. If it finds no `.git` up to and including `Q`, it looks on, only to classify: a `.git` above `Q` refuses
   `unsupportedLayout` (the project folder lies inside another repository, or its own `.git` was removed and the walk would
   otherwise reach the user's enclosing repository, for example a dotfiles repository in the home folder); none refuses
   `noRepository` (step 7). Outside every agent-writable root the walk goes up to `/`, as git's own discovery does.
   `GIT_CEILING_DIRECTORIES` is removed from the child's environment and not honoured. Cost: one `lstat` per path component per
   call (about ten), in memory otherwise. The scratch mounts are not affected: 3.8 step 6 already compares `realpath(worktree)`
   with `run.worktree`.
4. **`<W>/.git` is a regular file.** Read it with `SessionFileOpen.readRegularFile(_:limit:)` at 4096 bytes (refuses a link at
   the name, a FIFO, a directory and an oversize file without blocking). Parse `gitdir: <path>`, relative to `W` when not
   absolute, standardised lexically. Accept only when all of these hold, else refuse `pointerMismatch`:
   - the target `T` is lexically `<C>/worktrees/<name>`, where `<name>` is one path component (not empty, `.` or `..`);
   - when `W` is inside an agent-writable root, `C` is a **recorded common directory** (3.2); outside every agent-writable root,
     `C` need only pass the structural checks below (nothing there is agent-writable);
   - `realpath(C) == C` and `realpath(T) == T`, and `lstat` says both are directories;
   - `C` contains no entry named `commondir`;
   - `<T>/commondir` is a regular file (4096 bytes at most) whose content, resolved against `T` and standardised, equals `C`;
   - `<T>/gitdir` is a regular file whose content, standardised, equals `<W>/.git`.
   Location: work tree `W`, git directory `T`, common directory `C`.
5. **`<W>/.git` is a directory** (not a link). Accept only when `realpath(<W>/.git) == <W>/.git`, it contains no entry named
   `commondir`, and, when `W` is inside an agent-writable root, `<W>/.git` is a recorded common directory; else refuse
   `pointerMismatch`. Location: work tree `W`, git directory and common directory `<W>/.git`.
5a. **The common directory's children** (third review, the first critic's M2; chain 26). For the `C` of step 4 or 5, `lstat`
   `<C>/objects`, `refs`, `logs`, `worktrees`, `rr-cache`, `lfs`, `reftable` and `info` (each absent or a real directory) and
   `<C>/packed-refs`, `shallow`, `HEAD` and `config` (each absent or a regular file; `HEAD` must exist). A link, or anything else,
   refuses `linkBelowRoot` (LOG2 `link-below-root`). A link there makes git read and write outside the repository: objects, refs and
   reflogs (V), and `worktree prune` deletes the target's subdirectories (V). The step runs for every located call, inert queries
   included, and again whenever `S` is built or refreshed (3.12.2), so `S`'s links never point at a link. The identities of
   `<C>/objects`, `<C>/refs`, `<C>/logs` and `<C>/worktrees` join the location identity and are compared after every profiled call
   (3.5.4). Cost: twelve `lstat` calls per call. The SDK copy applies the same step (3.5.3).
6. **`<W>/.git` is anything else** (a link, a FIFO, a socket): refuse `gitEntryNotRegular`.
7. **No `.git` up to `/`.** If `cwd` is itself a bare repository (`HEAD` a regular file, `objects` and `refs` directories) outside
   every agent-writable root, the location is bare (git directory = common directory = `cwd`, no work tree). Otherwise, inside an
   agent-writable root, refuse `noRepository` (S5: git and the app must not disagree about whether a repository exists); outside,
   run with the pins and no location (an app temporary directory, a bundle staging area). **A read-class call refused with
   `noRepository` does not throw** (second critic, M6): the runner returns a failed result without spawning anything, status 128 and
   git's own text `fatal: not a git repository (or any of the parent directories): .git`, so probes such as
   `rev-parse --show-toplevel` in `WorktreeManager.create` keep their meaning and a first session in a sandboxed folder that is not
   a repository yet still initialises it. Every other refusal, and `noRepository` for any other class, throws as before.

A project whose recorded common directory is not a real directory (the project folder is itself a linked worktree or a submodule
checkout), or whose folder lies inside another repository (step 3), is refused for sandboxed sessions with `unsupportedLayout` and
message M8 (H3-D12; owner answer e4, 2026-11-16: no app git for those sessions).

Honest worktrees that git itself would repair (`git worktree repair`, after the user moved a folder) now refuse until repaired;
M3 says so.

#### 3.5.2 What it covers

- A `.git` file or a `commondir` file planted **before** the check: refused (finding 16; tests `foreignPointerRefused`,
  `commondirInMainGitDirRefused`, `commitNeverLandsInForeignRepo`).
- A link at the work tree, or at any directory between an agent-writable root and the work tree, planted **before** the check:
  refused (step 3; tests `worktreeReplacedByLinkBeforeCallRefused`, `intermediateDirectoryLinkRefused`). A Control project root
  replaced by a link inside the control base: left out of the snapshot, so refused (3.2; test `controlProjectRootLinkRefused`). A
  project's own `.git` removed so that the walk would reach an enclosing repository of the user's: refused
  (`walkStopsAtOutermostAgentRoot`).
- A `.git` file swapped **after** the check: git never reads it (V).
- A `commondir` file swapped after the check: config, hooks, `info/attributes`, `info/exclude` and objects still come from the
  explicit `GIT_COMMON_DIR` (V: a hostile `config` in the directory the swapped file named was not read). Refs do not: 3.5.4.
- `core.worktree` in any config: beaten by `GIT_WORK_TREE` (V).
- A link among the common directory's children planted **before** the check: refused (step 5a; tests
  `childLinkOfCommonDirRefused`, `pruneNeverFollowsALinkedWorktreesDirectory`). One swapped in **during** a call is 3.5.4's directory
  swap: detected afterwards, and the after-steps then do not run.

#### 3.5.3 The same rule elsewhere

- The SDK copy applies steps 3 to 7 without the recorded set, because the SDK cannot see the app's records without a new
  `public` declaration; it therefore uses the structural form of step 4 everywhere. The critic's argument shows why that still
  holds: a forged admin directory has to sit inside the other repository's own `.git`, which the agent can only create if it can
  already write that repository, and then it gains nothing new (H3-D13). A `public` seam that would let the app hand the SDK its
  recorded set is listed as PROPOSED in section 4.2. **The SDK's form of the link-free walk** (M2): without agent-writable roots
  the SDK cannot know where to stop following links, and the critic's simpler form (`realpath(cwd)` must equal the standardised
  `cwd`) would refuse every SDK call whose path passes through `/var` on macOS, which is what the hydrangea test suites'
  temporary directories do (140 test files use `FileManager.default.temporaryDirectory` without resolving it). So the SDK walks
  up lexically from the standardised `cwd` to the nearest `W` with a `.git` entry, requires `W` itself and every component between
  `W` and `cwd` to be real directories (`lstat`), and resolves only `W`'s parent with `realpath`. That refuses the work tree
  replaced by a link (test `linkedWorkTreeRefused`). What it does not refuse is a link at a directory above `W` but inside a
  mount (a worktree base replaced by a link), which leads to a real worktree of some other repository only if one exists at the
  same relative path with consistent pointers; the agent cannot see the host's file system outside its mounts to find one. This
  is a declared difference (4.3), closed by the PROPOSED seam. Step 5a (the common directory's children) needs no records and
  applies in the SDK unchanged (third review).
- The scratch-container mount check (3.8) uses steps 4 and 5 with the recorded set.
- The Hydrangea gate's `gitDir` (`AppStore+HydrangeaGate.swift:412`) becomes the recorded common directory.

#### 3.5.4 What remains, stated plainly

**Refs follow the `commondir` file (finding 19).** git's files ref store computes its common directory from the admin
directory's `commondir` file and ignores `GIT_COMMON_DIR` (S: `refs/files-backend.c` at v2.39.0 calls `get_common_dir_noenv`;
on `master`, `refs_compute_filesystem_location` does the same). A process in the container that rewrites `<T>/commondir`, or plants
a `commondir` in a main `.git`, between the app's check and git's start makes that one git process read refs from, and write
`refs/heads/<branch>`, `logs/refs/heads/<branch>` and (when a ref is deleted) `packed-refs` into, a directory of the agent's
choosing that the user can write (V: `update-ref` created `<dir>/refs/heads/probe` and `<dir>/logs/refs/heads/probe` in a
directory that was not a repository). The file names are git's and the content is ref lines; no program runs and no config is read
from there. The read side gives wrong counts or a failed command.

**A directory renamed and replaced by a link.** `GIT_DIR` and `GIT_COMMON_DIR` are paths. Where the parent of `C` or `T` is
agent-writable (`<root>/.git` inside a mounted root; every admin directory), a rename-and-link in the window makes that git process
use the link's target. The target's config is either agent-written (no worse than the agent writing `C/config`, which it can) or
another repository's honest config; the gain is writes (objects, refs, index) into another git repository the user owns. git
refuses a target that is not a repository.

**The work tree renamed and replaced by a link, after the check (second critic, M3).** `GIT_WORK_TREE` and the process's working
directory are paths too, and the work tree's parent is agent-writable in every layout (the worktree base is a mount, or lies inside
one). A background loop in the container that keeps swapping `W` between the real directory and a link to `~/.ssh`, `~/Documents` or
`~` makes the git process that starts inside the window use the link's target as its work tree. For `add -A`, git then hashes the
target's files into `<C>/objects`, which the agent can read, and the commit that follows records them; autoship then pushes them to a
remote the agent chose. The `add -A` comes from nvrsion's per-edit commit (its pathspecs are the agent's own edited paths, so they
can name `.ssh/id_ed25519`), from ship and autoship staging (`GeneratedOutputGuard.stageAll`), and from a snapshot's scratch-index
`add -A`. **Any directory the user can read can be copied into the agent's reach, with no user action.** No program runs: it is
confidentiality, through chains 3, 4 and 6, with exactly chain 10's effect. Landing 1 **detects and limits** it and does not prevent
it: the after-call check below also compares `W`'s identity, and the two app write paths compare it once more between `add` and
`commit` and skip the commit when it changed (nvrsion `land`, part H; ship and autoship finalize, part K0). The SDK runner has no
after-call check, so ship staging's `add -A` (which runs through it) is caught only by K0's comparison, and a snapshot's capture is
not detected at all: the snapshot's tree then holds the target's files and Hydrangea replicates it. The objects are already
written when the change is seen, so the agent can still read them in `<C>/objects`; what the skip prevents is the commit and the push
to a remote. With quarantine (3.10; owner answer d) every later call in that repository is refused until the app restarts. **The fix** is a
descriptor-based working directory: the runner opens `W` with `O_DIRECTORY | O_NOFOLLOW`, checks its identity against the location,
and spawns git with `posix_spawn_file_actions_addfchdir_np` to that descriptor and `GIT_WORK_TREE=.` (git does not change directory
when its working directory already is the work tree, S: `setup.c` `setup_explicit_git_dir`), so no later rename can change which
directory git uses. Foundation's `Process` cannot do that, so it needs the runner's own spawn path; that is later stage **G5**
(section 7), not H3.

All three are **detected**, not prevented: after every profiled call (every hook-firing call, as first written) the runner re-reads `<T>/commondir`, checks that `C` has no
`commondir`, and compares the device and inode of `C`, `T`, the work tree `W` and, from the third review, `<C>/objects`, `<C>/refs`,
`<C>/logs` and `<C>/worktrees` (by `lstat`, so a link has an identity of its own) with those taken at the check; a change logs LOG3
and posts notice M5 (section 3.10), and landing 1 quarantines the repository (H3-D42). The profile's after-steps (the config replay
and the pointer fix-up, 3.12.4) run only when this check passed.
The ref redirection and the directory swaps of `C` and `T` are closed only by keeping admin directories out of the agent's reach
(stage G3, section 7); the swap of `W` only by G5. The first two are data integrity, the third confidentiality; none is code
execution.

### 3.6 Pins

#### 3.6.1 The pin list, in argv order

Every call in every class gets these, app and SDK unless noted. Status: **V**, **S** as in the header; **D** from git's
documentation, not probed; **B** proven by the part's behaviour test at build time; **M** checked on a Mac in the drills.

| # | Pin | Closes | Status |
|---|---|---|---|
| a1 | `-c core.fsmonitor=false` | the fsmonitor hook program; beats repository config, includes and `config.worktree`; reaches submodule child git | V |
| a2 | `-c core.hooksPath=/dev/null` (POSIX); on Windows an app-owned empty directory (H3-D10) | every hook from the hooks directory | V |
| a3 | `-c core.unsetEnvVars=PERL5LIB` | a repository value that would strip `GIT_CONFIG_PARAMETERS` and `GIT_ALLOW_PROTOCOL` from git's children on Windows (chain 13); harmless elsewhere | S; Windows U |
| a4 | `-c diff.external=` | external diff program. The empty value means "run the empty program", not "unset" (V: a child that reached it reported "cannot run"); it is harmless only because every porcelain diff the app runs gets `--no-ext-diff` (3.6.2), so a new porcelain diff call must keep that flag | V |
| a5 | `-c core.pager=cat` | pager (git runs none without a terminal anyway) | D |
| a6 | `-c core.editor=true -c sequence.editor=true` | editor | V (environment form) |
| a7 | `-c core.askPass=` | askpass program | V |
| a8 | `-c core.alternateRefsCommand=` and `-c core.gitProxy=` | the alternates helper in negotiation; the `git://` proxy (also unreachable: `git://` is not an allowed transport) | D |
| a9 | `-c log.showSignature=false -c merge.verifySignatures=false` | the signing program run by `log`, `show`, `merge` (chain 8) | V |
| a10 | `-c submodule.recurse=false -c fetch.recurseSubmodules=false -c push.recurseSubmodules=no` | child git in submodules, whose own config is agent-writable and never checked | D; B |
| a11 | `-c gc.auto=0 -c maintenance.auto=false` | automatic gc and maintenance (and the `pre-auto-gc` hook) after commit or fetch | D |
| a12 | `-c http.saveCookies=false -c http.cookieFile=` | the unscoped cookie jar (the URL-scoped forms: 3.6.3) | V (unscoped) |
| a13 | `-c color.ui=false` | colour codes in parsed output | D |
| a14 | `-c alias.lfs= -c alias.remote-https= -c alias.remote-http=`, and `-c alias.credential-<n>=` for every user credential helper named by a bare name `<n>` | git falls back to a repository alias when a non-built-in's program is missing (chain 15); an empty alias makes git fail instead of running anything | V (empty alias: "expansion of alias failed") |
| a15 | `-c diff.submodule=short` | the child `git diff` that `diff.submodule=diff` makes git start inside a submodule (`submodule.c`, `show_submodule_inline_diff`): the child gets the pins through `GIT_CONFIG_PARAMETERS` but none of the verb flags, so a `diff.<d>.command` in the submodule's own config would run (second critic, M1). Single-valued; the command line is read last | V (2.39.5, 2.47.3) |
| a16 | `-c status.submoduleSummary=false` | the child `git submodule summary` that long-format status output starts (in `commit` when it has nothing to commit, V on 2.47.3); that child then runs git inside each submodule | V (2.47.3: the child is gone with the pin) |
| a17 | `-c diff.ignoreSubmodules=dirty` | the child `git status --porcelain=2` that `commit` starts inside every populated submodule when it has nothing to commit, which runs the submodule's own clean filter (chain 23). A repository's or `.gitmodules`' `submodule.<name>.ignore=none` beats this pin (V); landing 2 as first written would have added per-name pins (3.9.4), which are not built (H3-D57): the forms that remain are closed by 3.12.4 | V (2.47.3) |
| b | git 2.55 and later: `-c hook.<event>.enabled=false` for each event of 3.4 | a second line only (this revision): defeated by a decoy key in any config git reads (step 0), and the profile reads none that could hold one | S; V defeated (step 0) |
| c1 | `-c credential.helper=` (the empty value resets the whole list, URL-scoped helpers included). Omitted for an exempt location (3.6.6) | repository-local and URL-scoped helpers | V |
| c2 | then the user's system and global helper entries (`credential.helper` and `credential.<url>.helper`), in their file order, from the snapshot (3.6.5). Omitted for an exempt location, where git reads them itself in today's order | keeps osxkeychain, `gh auth git-credential`, Git Credential Manager | V |
| d1 | `-c gpg.program= -c gpg.openpgp.program= -c gpg.x509.program= -c gpg.ssh.program= -c gpg.ssh.defaultKeyCommand=`, each set to the user's system/global value, else git's default program resolved to an absolute path on the filtered PATH (`gpg`, `gpg`, `gpgsm`, `ssh-keygen`), else empty for `defaultKeyCommand`. Omitted for an exempt location (3.6.6) | repository-local signing programs | D; B |
| d2 | `-c commit.gpgSign= -c tag.gpgSign= -c gpg.format= -c user.signingKey=`, each set to the user's system/global value, else `false`, `false`, `openpgp`, and empty. Omitted for an exempt location (3.6.6) | signing with the user's own key over agent-chosen content (chain 18) | D; B |
| d3 | `-c filter.lfs.clean= -c filter.lfs.smudge= -c filter.lfs.process= -c filter.lfs.required=`: the user's system/global values when they define `filter.lfs`; else, when only the repository's own config defines it and git-lfs is found (3.11), `<abs git-lfs> clean -- %f`, `<abs git-lfs> smudge -- %f`, `<abs git-lfs> filter-process`, `true`; else all three commands empty and `required=false`. In the user's values, a leading bare word `git-lfs` (what `git lfs install` writes) is replaced by the absolute path of 3.11, quoted, when git-lfs is found (second critic, S4); any other value is passed as written | a repository override of the LFS commands; no LFS driver at all for a user who has none (S2); and the Finder-launch failure of today, where the app runner's launchd `PATH` has no `/opt/homebrew/bin` | V (pin of a known driver name) |
| e | every entry of the caller's own `GIT_CONFIG_COUNT` whose key is pinned or reset above, re-emitted as `-c` in its COUNT order (for an exempt location, where c1, c2, d1 and d2 are omitted, those keys are not re-emitted and reach git through `GIT_CONFIG_COUNT` as today) | Managed Git: the token mode's `credential.helper=store --file=<temporary file>` survives the reset; the signing mode's `gpg.ssh.program=/usr/bin/ssh-keygen` and the rest survive their pins | V (order) |
| f | landing 2 only: empty pins for every driver, merge-driver and hook name the config check saw (3.9.4) | a name present at check time, neutralised race-free | V (pin of a known name) |
| g | third review (the second critic's item 7): `-c filter.<d>.required=true` for every required marker of 3.12.2 (at most 16 names; more makes the profile unavailable, M11), **only** for a profiled call whose verb stages or checks out: `add`, `commit`, `stash`, `checkout`, `switch`, `restore`, `reset`, `merge`, `rebase`, `cherry-pick`, `revert`, `am`, `apply --index`, `read-tree -u`, `worktree add`, `rm`, `mv`, `update-index --add`. No other verb gets it | a commit of a filtered file's raw work-tree bytes (in a git-crypt repository the plaintext): git refuses instead (V); reads see an undefined filter and compare raw content, as owner answer e2 records | V (2.39.5, 2.56.1 in `S/config`; the command-line form is single-valued and read last) |

Then the caller's leading global options (including Managed Git's `-c` signing flags, which therefore win), the verb, the verb
flags (3.6.2) and the caller's other arguments.

**Accepted by both ends of the supported range (step 0b, V on 2.39.5 and 2.56.1).** With every pin of this table (a1 to a17, row b
for all 24 events, c1, d1 to d3, and a row-g marker) and the environment of 3.6.4, the app's forms of `clone`, `status`, `diff`
(with and without `--no-index`), `diff-index`, `diff-files`, `log -p`, `show`, `blame`, `add -A`, `commit --trailer`, `fetch`,
`pull --ff-only`, `ls-remote`, `merge`, `stash push` and `pop`, every inert `rev-parse` flag, `push` to a local bare repository, and
the runner's own `config --file` edits and `config --show-scope --show-origin --includes -z --get-regexp` exited as plain git does,
with no warning or error. On 2.39.5 `hook.<event>.enabled` is an unknown key and is ignored, as intended. A value given with no
`=` on the command line (`-c <key>`) is how rows c2, d1, d2 and d3 pass a user entry that has no value (3.12.2, H3-D88): git
reads it as `true`, as it reads a valueless entry in a file (D, git(1)'s `-c`; not probed by step 0b, R1's
`valuelessEntryWrittenAsBareName` and C's argv tests cover the form). Row e never has one: a `GIT_CONFIG_COUNT` entry always has a
`GIT_CONFIG_VALUE_<n>`.

**Child git in a submodule: every place git starts one** (second critic, M1, and this revision's survey). A child git started inside a
submodule reads the submodule's own config, which an agent can write and nothing checks; it inherits the pins through
`GIT_CONFIG_PARAMETERS` but none of the verb flags. The places, and what H3 does about each (probes on 2.47.3 unless marked):

| Where git starts the child | Trigger | H3 |
|---|---|---|
| inline submodule diff in `diff`, `log -p`, `show` (also the nvrsion `sessionDiff` tree-to-tree patch) | `diff.submodule=diff` in repository config | pin a15 (V on 2.39.5 and 2.47.3) |
| submodule dirty check in `status`, `diff`, `diff-index`, `diff-files` | a populated submodule; default on | flag `--ignore-submodules=dirty` (3.6.2), which beats `submodule.<name>.ignore=none` (V); `diff-index` and `diff-files` gain it in this revision (no app call uses them today; the flag protects a future one) |
| submodule dirty check in `commit` when it has nothing to commit | default on | pin a17; beaten by a per-name `submodule.<name>.ignore=none` in config or `.gitmodules` (V): chain 23. Closed in landing 1 by `--allow-empty` after the runner's pre-check (3.6.2, 3.12.4): git starts this child only when it has nothing to commit and `--allow-empty` is absent (S, `builtin/commit.c` `prepare_to_commit`, step 0b) |
| `git submodule summary` from long-format status | `status.submoduleSummary=true` | pin a16 |
| recursive fetch into submodules | `fetch.recurseSubmodules`, and `submodule.<name>.fetchRecurseSubmodules`, which beats the `-c fetch.recurseSubmodules=false` of a10 (D, documented precedence) | flag `--no-recurse-submodules` for `fetch` and `pull` (3.6.2); the child would also be limited by `GIT_ALLOW_PROTOCOL` |
| recursive push | `push.recurseSubmodules` | a10, and flag `--no-recurse-submodules` for `push` |
| recursive checkout, reset, merge, switch, `worktree add` | `submodule.recurse` | a10 (no per-submodule key exists) |
| `grep`, `ls-files` across submodules | `submodule.recurse` (grep); `--recurse-submodules` (both) | a10; the app passes neither flag and runs neither verb today |
| `stash` and `describe --dirty` | a populated submodule with `submodule.<name>.ignore=none` | the child ran with the per-name override in place and not without it; no app call runs `describe`; autoship's `stash push` is covered as chain 23 is |

Merges of submodule commits (`merge-ort`) and `diff --submodule=log` read the submodule's objects in-process: data only.
`clone --recurse-submodules` is never passed.

**Credential helper order (M4).** git asks helpers in the order it reads them: system, global, local, then `GIT_CONFIG_COUNT`,
then the command line (V: with a global, a local and a COUNT helper each answering, the global one won; without the global, the
local one). Today a token-mode push therefore asks the user's global helpers first and the managed token helper last. Rows c1, c2
and e keep exactly that order minus the repository's own helpers: reset, user helpers, then the caller's. Test
`callerConfigCountHelperSurvivesReset` proves it with real git and `credential fill`; drill O6 proves a token-mode push.

**The pins in the profile.** Every pin of this table is still passed to every profiled call and every no-location call. Rows c2,
d1, d2 and d3 are how the user's own programs (keychain helpers, 1Password signing, global LFS) reach git, because the profile reads
neither the system nor the global file; the other rows are a second line.

**Deliberately not set (H3-D3, H3-D4).** `GIT_CONFIG_NOSYSTEM` and `GIT_CONFIG_GLOBAL` for an inert query (it reads the plain
location's config to report it; system and global config are the user's and not agent-writable). In the profile they are set (3.12);
H3-D3's "system and global config stay in effect" now holds only for inert queries; `GIT_ATTR_NOSYSTEM`; `GIT_ATTR_SOURCE` and `--attr-source` (they need git 2.40
or later and do not cover `$GIT_COMMON_DIR/info/attributes`, V); `--no-verify` (redundant with the hooks pin, covers fewer hooks).

#### 3.6.2 Verb flags inserted by the runner

Inserted directly after the verb, so before any `--`:
- `diff`, `log`, `show`: `--no-ext-diff --no-textconv --no-color`. `blame`: `--no-textconv`. (Commit, merge, rebase and stash run
  no textconv or external diff under the pins, V, so they need none.)
- `status`, `diff` without `--no-index`, `diff-index` and `diff-files`: `--ignore-submodules=dirty`. The flag beats a repository's `submodule.<n>.ignore`
  (V) and stops git from running `status` inside a submodule, whose config nothing checks. Consequence: edits inside a
  submodule's working tree no longer count as changes; a moved submodule commit still does. Owner answer c (2026-11-16):
  submodule edits are ignored, and the flag stays.
- `fetch`, `ls-remote`, `pull`, `clone`: `--upload-pack=git-upload-pack`, except for a bundle source. `push`:
  `--receive-pack=git-receive-pack`. A `-c remote.<r>.uploadpack=` pin does not work (V: multi-valued, the first value wins);
  the flags do. Over https the flags are accepted and ignored (V for `--receive-pack`).
- `fetch`, `pull`, `push`: `--no-recurse-submodules`, except for a bundle source. A repository's
  `submodule.<name>.fetchRecurseSubmodules` beats the `-c fetch.recurseSubmodules=false` of row a10; the flag beats both (D).
- `commit` (step 0b; H3-D89): `--allow-empty`, inserted by the runner (part R2), not by `prepare`, and only after the runner's own
  pre-check of 3.12.4 found something to commit. With it git never reaches the work-tree status that starts the submodule child of
  chain 23 (S, `builtin/commit.c`: that status runs only when there is nothing to commit and `--allow-empty` is absent); a lost race
  between the pre-check and the commit gives an empty commit, which is data, never a child git. A `commit` that already carries
  `--allow-empty` (`ProjectCloner.initRepo`'s seed commit) is passed as it is.

#### 3.6.3 URL-scoped forms

The rule, stated generally: every pinned key that git also reads in a URL-scoped form must be either reset by an empty value
(credential helpers: row c1, V) or refused in its scoped form by the config check (landing 2). git's URL matching ranks a more
specific URL subsection above an unscoped command-line value (V: `http.<url>.cookieFile` with `http.<url>.saveCookies=true` in
repository config wrote the cookie file despite `-c http.saveCookies=false -c http.cookieFile=`), and the subsection is the
agent's choice, so landing 1 cannot pin it.

The URL-scoped keys that name files, refused in their URL-scoped form by landing 2 for network verbs:
`http.<url>.cookieFile`, `http.<url>.saveCookies`, `http.<url>.sslCert`, `http.<url>.sslKey`, `http.<url>.sslCAInfo`,
`http.<url>.sslCAPath`, `http.<url>.sslCertPasswordProtected`, `http.<url>.pinnedPubkey`, `http.<url>.proxySSLCert`,
`http.<url>.proxySSLKey`, `http.<url>.proxySSLCAInfo`, `http.<url>.proxySSLCertPasswordProtected`. Only the first two write a
file; the rest make git read a file the repository names. None runs a program. `credential.<url>.helper` is reset (row c1);
`credential.<url>.username` and `http.<url>.extraHeader` are data. Until landing 2, a push to a server the agent chose can
overwrite a file of the agent's choosing with cookie lines (chain 14).

#### 3.6.4 The environment

| Key | Value | Why |
|---|---|---|
| `PATH` | the filtered list of 3.4 | agent-written programs on PATH (chain 17) |
| `GIT_DIR`, `GIT_COMMON_DIR`, `GIT_WORK_TREE` | from the location (3.5); removed when there is none | pointer redirection, `core.worktree` |
| `GIT_SSH_COMMAND` | the caller's (Managed Git) when present; else the inherited value (the user's own shell); else the user's system/global `core.sshCommand` from the snapshot; else the inherited `GIT_SSH`, quoted; else `ssh` resolved to an absolute path on the filtered PATH. For an exempt location (3.6.6): the caller's, else the inherited value, else unset, so git applies its own order (`core.sshCommand` from any scope, then `GIT_SSH`, then `ssh` on the filtered PATH) | a repository `core.sshCommand` (the environment beats config, D) |
| `GIT_ALLOW_PROTOCOL` | `https:ssh:http`; `file` appended only as 3.7 says; SDK: empty unless `file` | `ext::`, local transports and their programs, rewrites to local paths, `protocol.*.allow` in config |
| `GIT_PAGER`, `GIT_EDITOR`, `GIT_SEQUENCE_EDITOR` | `cat`, `true`, `true` | as the pins |
| `GIT_ASKPASS` | set and empty | askpass (V). Step 0b: git takes the empty value as "no askpass" and does not fall back to `SSH_ASKPASS` (V on 2.39.5 and 2.56.1: `credential fill` with an `SSH_ASKPASS` marker ran no marker) |
| `GIT_TERMINAL_PROMPT`, `GIT_OPTIONAL_LOCKS` | `0`, `0` (kept from today) | prompts; opportunistic index writes |
| `GIT_NO_LAZY_FETCH` | `1` for every inert query (third review, the second critic's item 10); not set for a profiled call, whose lazy fetch in a partial clone reads only `S`'s keys (H3-D73) | a lazy fetch from the plain location, which would read the repository's URL-scoped `http.*` keys (chain 14). git 2.45.0 and later, and the maintenance releases from 2.39.4 (2024-05), honour it; 2.39.3 and older ignore it (step 0b: S, `promisor-remote.c` at 2.39.4 and 2.39.5; V on 2.39.5), and there the inert list's reading no object holds (V, step 0b). Apple Git-146 is a 2.39.3 and Apple Git-154 a 2.39.5 (drill O29) |
| `GIT_OBJECT_DIRECTORY` | `<C>/objects`, canonical, for every located call (third review, the first critic's S2) | `extensions.objectStorage` above the ceiling moves the object store (chain 30); git ignores the extension's path when the variable is set (V on `master`). git drops it from a submodule child's and a local transport child's environment (`local_repo_env`), so children are unaffected (step 0b, V on 2.39.5 and 2.56.1: a profiled `push` to a local bare repository put its objects there, and a relative `objects/info/alternates` entry resolved as in plain git) |
| removed from the inherited environment | `GIT_EXTERNAL_DIFF`, `GIT_CONFIG_PARAMETERS`, `GIT_CONFIG`, `GIT_CONFIG_COUNT` and its `KEY_n`/`VALUE_n`, `GIT_PROXY_COMMAND`, `GIT_SSH`, `GIT_CEILING_DIRECTORIES`, `GIT_INDEX_FILE`, `GIT_OBJECT_DIRECTORY` (then set by the rule for a located call, above), `GIT_ALTERNATE_OBJECT_DIRECTORIES`, `GIT_EXEC_PATH`, `GIT_TEMPLATE_DIR` | leakage from the shell the app was launched from; the caller's own values of `GIT_INDEX_FILE`, `GIT_CONFIG_COUNT` and `SSH_ASKPASS*` are kept. For an exempt location `GIT_SSH` is kept from the inherited environment (it is the user's, and git ranks it below `core.sshCommand`, as today) |

The locked keys (`PATH`, `GIT_ALLOW_PROTOCOL`, `GIT_PAGER`, `GIT_EDITOR`, `GIT_SEQUENCE_EDITOR`, `GIT_ASKPASS`,
`GIT_TERMINAL_PROMPT`, `GIT_OPTIONAL_LOCKS`, the three location keys, `GIT_OBJECT_DIRECTORY` and `GIT_NO_LAZY_FETCH` where the
table sets them (third review), and the absence of `GIT_EXTERNAL_DIFF`,
`GIT_CONFIG_PARAMETERS`, `GIT_CONFIG` and `GIT_PROXY_COMMAND`) are set again after the caller's environment is merged.

#### 3.6.5 User programs

`HostGitUserProgramCache` runs, once per common directory, through the runner with the fixed pins only (no user programs, no
option R, no config check, so it cannot recurse):
`git config --show-scope --show-origin --includes -z --get-regexp '<pattern>'`, in the repository (so a global
`includeIf "gitdir:…"` evaluates as it does for the user), where `<pattern>` matches `credential.helper`,
`credential.<url>.helper`, `core.sshcommand`, `gpg.program`, `gpg.<format>.program`, `gpg.ssh.defaultkeycommand`, `gpg.format`,
`user.signingkey`, `commit.gpgsign`, `tag.gpgsign` and `filter.lfs.(clean|smudge|process|required)`. `git config` runs no program
(V). It keeps an entry only when its scope is `system` or `global` **and** its origin file lies outside every agent-writable root
and outside the repository's common directory and work tree (S6: a global include into an agent-writable file is not the user's).
It also records whether the repository's own config defines any `filter.lfs.*` key (row d3). Cached 5 minutes per common
directory, and dropped at once when any origin file it saw, or `~/.gitconfig` or `$XDG_CONFIG_HOME/git/config`, changes size or
modification time. Caps: 8 helper entries, 16 filter entries; truncation is logged. Values are never logged.

What it does not cover in landing 1: keys other than these that a global include brings in from an agent-writable file (for
example a filter definition) still reach git. Landing 2's check also scans system and global include targets that lie inside an
agent-writable root (3.9.2).

#### 3.6.6 What honest users lose (second critic, M7), and the exemption for projects never sandboxed (owner answer e7)

In **every repository the app runs git in that is not exempt (below)**, rows c1, d1 and d2 and the `GIT_SSH_COMMAND` rule of 3.6.4
replace the repository's own settings with the user's global ones:
- a repository-local `core.sshCommand` (the usual way to use a second ssh key, for example a work account, in one repository) is
  replaced by Managed Git's, the inherited, the global, or the default `ssh`;
- a repository-local `credential.helper` (for example `store` for one server) is reset;
- repository-local `commit.gpgSign`, `tag.gpgSign`, `gpg.format`, `user.signingKey` and `gpg.*.program` give way to the global
  values, or to off.

So a user with two accounts who set an ssh key in one repository gets Nucleic pushes made with the default key: refused, or made
as the other account. A user who signs commits in one repository only, which is common where branch protection requires signed
commits, gets unsigned commits from Nucleic, and the server rejects the push. A repository-local credential helper is not asked, so
with prompts disabled the push fails. `includeIf` sections in the **global** config keep working, because their scope is global:
moving a per-repository identity into a global `includeIf "gitdir:…"` section is the way to keep it in a sandboxed project.

**The exemption (owner answer e7, option b, 2026-11-16; H3-D44, H3-D49).** For a project no container has ever written, the
replacement buys nothing: its agent runs on the host and could change those files directly. Such a project keeps its
repository-local settings.
- **Who is exempt.** A recorded common directory is in `HostGitTrustSnapshot.exemptCommonDirectories` when every project recorded
  with it has `project.sandbox == nil` and `project.isNucleicControlled == false`, and its bounded-canonical root (3.2) lies outside
  every agent-writable root of the same snapshot (a never-sandboxed project folder nested inside a sandboxed project's root, a worktree
  base, the control base or the sessions root is writable by a container, so it is not exempt). `HostGitTrustSnapshot.make` and
  `merging(projects:)` compute the set; `initial` has none. Why `sandbox == nil` is the test: a container is only ever created for a
  project whose `effectiveSandbox` is non-nil, which needs a stored `sandbox` with `enabled` or a Control project; the settings sheet
  stores a `sandbox` on every save, and nothing in the tree sets it back to `nil` (step 0 re-checks this, fact S0-8). A user who once
  saved the settings sheet without a sandbox loses the exemption; that errs safe. Switching the sandbox on stores a `sandbox` and ends
  the exemption for good, even if it is switched off later: the owner accepted this with the answer.
- **The flag.** The app runner sets `HostGitSpawnRequest.keepsRepositoryPrograms = trust.keepsRepositoryPrograms(commonDirectory:)`
  for the call's location (false with no location); `HostGitHardening.prepare` reads it. The SDK runner has no snapshot and no
  exemption (4.3).
- **What an exempt location keeps.** Its repository-local `core.sshCommand` (no `GIT_SSH_COMMAND` from the snapshot; Managed Git's
  or the inherited value still wins, as today; 3.6.4); its `credential.helper` entries (rows c1 and c2 omitted, so git asks system,
  global, local and then Managed Git's `GIT_CONFIG_COUNT` helpers in today's order); its signing keys and programs (rows d1 and d2
  omitted). Row e re-emits only entries whose key is still pinned. **Under the app-owned profile** (this revision) git reads no
  repository, system or global file, so "git reads them itself" no longer happens on its own: for an exempt location the builder of
  `S` (3.12.2) also carries, from `<C>/config` and from the user's system and global files, the keys `core.sshcommand`,
  `credential.helper`, `credential.<url>.helper`, `gpg.program`, `gpg.<format>.program`, `gpg.ssh.defaultkeycommand`, `gpg.format`,
  `user.signingkey`, `commit.gpgsign` and `tag.gpgsign`, in git's order (system, global, then the repository's, into `S/global` and
  `S/config` respectively), so git asks the same helpers in the same order as today (H3-D61). No other program key is carried for an
  exempt location: its repository hooks, filters and merge drivers do not run, as for every repository (owner answer a). **Not
  carried, accepted (H3-D101):** keys kept in a linked worktree's own `config.worktree` (with `extensions.worktreeConfig`); a project
  that keeps its ssh, credential or signing keys there gets the global values or the default in that worktree's app calls.
- **What it still gets.** Every other pin (a1 to a17, b, d3), the verb flags, the location rule, the PATH filter, the transport
  allow-list, the LFS step, the app-owned profile for every profiled call (with its e7 keys), part K0, the after-call check and quarantine.
- **Tests** (the question's list: one per kept setting, and one that the exemption ends when a sandbox is stored):
  `exemptLocationKeepsLocalSshCommand`, `exemptLocationKeepsLocalCredentialHelper` and `exemptLocationKeepsLocalSigning` (real git:
  a repository-local marker `core.sshCommand`, helper and `gpg.ssh.program` are the ones git uses, and a non-exempt request in the
  same repository does not use them; part C); `prepareOmitsC1C2D1D2OnlyWhenExempt` (pure; part C);
  `exemptionEndsWhenSandboxStored` (a project with `sandbox == nil` is exempt; the same project with a stored, disabled `sandbox` is
  not; part A); `exemptSetExcludesControlAndNestedProjects` (part A); `runnerSetsKeepsRepositoryProgramsFromSnapshot` (part D).

### 3.7 Transports

- **Allowed:** `https`, `ssh`, `http` for the app; nothing for the SDK, which never contacts a remote (H3-D5). Plain `http` stays
  allowed because some users have internal plain-http remotes; transport security is not this threat (owner answer e6,
  2026-11-16: plain `http` stays allowed).
- **`file` for a bundle.** Added for `fetch`, `clone` and `ls-remote` when the source argument is an existing regular file (a
  bundle), in both copies. Transfers, restores and lane arrivals (`TransferRepository.swift:153`, `HydrangeaNodeLanes.swift:9611`)
  use bundles only; the SDK runs no other network verb (C).
- **`file` for "Convert to control".** Exactly one production call: the clone in `runCloneIntoControl` (`AppStore.swift:8403`,
  inside its `Task.detached`, which does not inherit task-locals, so the scope is set inside the detached closure). It clones the
  project's own root, a local folder the user picked when they added the project. It runs under
  `HostGitSpawnPolicy.$current.withValue(.allowingLocalClone)`, with hooks off, `--upload-pack` pinned, and only after the source
  passes the location rule (3.5; a pointer at its root refuses the convert with M8). git's default local clone copies objects and
  refs without running `upload-pack` in the source (D: `git clone --local`); whether any program from the source's config can run
  on that path is U, settled by drill O9 with markers. Nothing else in the app gets `file`. The two calls after the clone
  run inside the pending scope of 3.2, so the new clone's `origin` ends pointing at the source's upstream, as today.
- **Tests.** An override compiled only `#if DEBUG` in both copies lets the test suites keep their local bare remotes (S8). It is
  **task-local, never process-wide** (second critic, S3: Swift Testing runs tests in parallel in one process, so a process-wide
  override set by one fixture made another test that expects `file` to be refused pass or fail by order). In the app,
  `HostGitSpawnPolicy.$testOverride` is set by a test trait, `.localGitTransport` (a `TestTrait, SuiteTrait, TestScoping` like
  the existing `IsolatedContainerSettingsTrait` in `Tests/NucleicCoreTests/Support.swift`), on the suites step 0 lists;
  `GitTestSupport` no longer sets anything. In the SDK, `HostGitHardening.$testLocalTransport` (a `package` task-local, so
  hydrangea's own tests can set it through a trait of their own) replaces the process environment key, and a call's own `env`
  dictionary holding `HYDRANGEA_HOSTGIT_TEST_LOCAL_TRANSPORT=1` also enables it for that one call. A task-local does not reach a
  `Task.detached` body; step 0 lists any test whose local-remote git runs in a detached task, and that test sets the override
  inside it. App tests do not need SDK `file` transport: the SDK's production code uses bundles only (above), and a test that
  needs a non-bundle local remote through the SDK is testing a path that does not exist in production and is changed to a bundle.
- **What fails.** An app fetch or push whose remote is a folder on the Mac (a push there would run the target repository's hooks,
  V, even with the client's hooks off). git reports "transport 'file' not allowed"; the runner maps that to notice M4 and log line
  LOG7. `ext::`, `fd::`, helper transports (`<helper>::<url>`, `remote.<r>.vcs`) fail the same way (V). Owner answer e1
  (2026-11-16): folder remotes stay refused; "Convert to control" is the one local clone.

### 3.8 The scratch container's mounts (F2)

`ScratchContainerMounts.select` (section 4.1) replaces `GitDirResolver.commonDirMount` in the `create` branch of
`handleLinuxContainerCall`. A scratch container gets **no host path that is not a mount root of its parent session container**,
and only the roots it needs. Inputs, all app records: the session's host worktree (`run.worktree`), the parent's spec
(`run.container`, whose mounts `SessionController.containerSpec` built) and the recorded project root (`run.vmShareRoots.first`,
which `SessionController.vmShareRoots` fills with `GitWorktreeManager.canonical(project.rootPath)`, H3-D14), plus the trust
snapshot.

1. No parent spec: refuse `noParentContainer` (the tool is offered only to sandboxed sessions, `allowsAgentContainers`).
2. Candidates: the parent's mounts whose host path is an ancestor of, or equal to, the worktree or `<root>/.git`. A candidate nested
   inside another candidate is dropped (a nested root, such as a worktree base inside the project root, can be renamed through the
   outer one). Each keeps its `readOnly`.
3. The worktree is not covered: refuse `worktreeNotCovered`.
4. A selected root that lies strictly inside another agent-writable root of the snapshot (project B's root inside project A's, a
   per-session Control project inside the control base) is refused `nestedRoot`: some other container could rename it.
5. The worktree's pointer passes steps 4 and 5 of the location rule with the recorded set (3.5.1); a failure refuses with the same
   code (`pointerMismatch`, `gitEntryNotRegular`).
6. Immediately before `manager.ensureRunning(spec)`: `realpath` of every selected root equals the recorded path, and `realpath` of
   the worktree equals `run.worktree`; else refuse `rootMoved` or `worktreeMoved`.
7. Mounts: the selected roots, each at its own path. The container's working directory stays the worktree; it is resolved inside
   the guest, which sees only mounted paths.

**Why there is no window.** Every selected root is a mount point inside the parent container, which the agent cannot rename from
inside it, and by step 4 it is not inside any other container's mount, so no container can rename it or any of its ancestors
between step 6 and the engine's share creation. The worktree directory and the pointer files are no longer mount sources: swapping
them changes only what the guest sees inside a tree it already sees. This holds against every container the app runs; a host
process of the user is outside the threat.

**Trade-off.** In the shared layout the scratch container now sees the whole control base, as its parent already does; today it
saw the worktree and one common directory. That is no new exposure, and it removes every source that a file or a link decides.
A custom image's boot code runs as soon as the container starts, before any check after the start could act, which is why the
rule removes swappable sources rather than checking after the start.

**Also in this part.** The gate's `gitDir` (`hydrangeaGateSessionInfo`, `AppStore+HydrangeaGate.swift:404-414`) becomes the
recorded common directory for sessions with a worktree. `GitDirResolver.commonDir` and `commonDirMount` are deleted; their two
callers are the two sites above (C). Leased scratch execs are unaffected: the lender rebuilds the spec with no mounts
(`WorkspaceLeasePolicy.swift:239`). Creating the per-session container itself (`SessionController.containerSpec` mounting
`rootPath` and the worktree base unchecked) has the same cross-container rename question; it is handed to H2 (open point 10.6).

### 3.9 The closed-list config check (landing 2)

**Not built under the recommended answer to question h (H3-D57); kept for the record and for alternative b.** The check existed
because calls outside option R's read scopes read repository config. Under the app-owned profile for every call, no call that can
run a program reads it: the inert queries read it and run nothing (3.3). So the check would refuse keys that no app git reads, and
its race (3.9.6) has nothing left to race. Its closed list survives in a smaller form as the profile's list of carried data keys
(3.12.2), which is the opposite polarity: nothing outside the list reaches git, instead of everything outside the list being
refused. If the owner chooses alternative b or c of question h, this section is built as written, with landing 2. (Not chosen: owner, 2026-11-16, answer a.)

#### 3.9.1 When it runs

For **every** call that has a location (3.5), in every class, in the app runner, immediately before spawn, with no cache (H3-D6):
a few small reads. It does not run for calls inside an option R read scope that use the app-owned read location (3.12), because
those never read repository config. The keys it refuses depend on the class:

| Refused for | Keys |
|---|---|
| every call | `filter.<d>.*` for any `<d>` other than `lfs` (subsection compared byte for byte: `[filter "LFS"]` is another driver, V); `core.unsetenvvars`; `alias.<name>` when `<name>` is not a git built-in (built-ins cannot be shadowed, so honest aliases of built-in names keep working); `lfs.customtransfer.*`, `lfs.standalonetransferagent`, `lfs.extension.*` (compared case-insensitively, N1); `submodule.<n>.update` whose value starts with `!`; any key of `include`/`includeif.*` other than `path`; an unknown key in a section git defines; a file it cannot parse; an include target that is a link, a FIFO, a directory, oversize, or beyond the depth or total limits |
| hook-firing calls | `hook.*` (any key, any name; chain 12); any key of a section git does not define, when the running git is newer than the ceiling or its version is unknown ("strict", 3.9.3; owner answer g: reads are not strict) |
| merging calls (`merge`, `merge-tree`, `rebase`, `cherry-pick`, `revert`, `pull`, `stash`, `am`, `checkout -m`, `apply --3way`) | `merge.<d>.driver` |
| network calls | the URL-scoped file keys of 3.6.3 |

A guarded call with no location inside an agent-writable root has already been refused by 3.5.1 step 7 (S5).

#### 3.9.2 What it reads

`HostGitRepositoryGuard` reads, with its own parser and no git process:
- `<C>/config`; `<T>/config.worktree` always, whatever `extensions.worktreeConfig` says (an over-approximation);
- include targets, transitively: `include.path` and every `includeIf.<condition>.path` whatever the condition, relative to the
  including file, `~/` expanded, depth 10 as in git, 256 KiB per file and 1 MiB in total, every file through
  `SessionFileOpen.readRegularFile(_:limit:)`; a missing target is ignored, as git ignores it;
- the user's system and global config files, only to find their include targets, and of those only the targets that lie inside
  an agent-writable root, which are then checked like repository config (S6).

**The parser works on bytes** (`[UInt8]`, not `String`, because in Swift `"\r\n"` is one `Character` and splitting on `"\n"` does
not split it), compares without Unicode canonical equivalence, and handles exactly what git accepts (S4, each case V on 2.39.5
and each with its own test): a section header and a key on one line (`[filter "x"] clean = …`); CRLF line ends; a NUL inside a
comment, which git ignores; subsection names case-sensitive and compared byte for byte; escape sequences inside quoted subsections
(`[filter "l\fs"]` equals `lfs`); the legacy form `[section.Sub]`, lowercased to `sub`; a value continuation (`\` at line end)
that swallows a following `[section]` line; quotes, escapes, `;` and `#` comments, and bare boolean keys. A byte-order mark at the
start makes git 2.39 fail ("bad config line 1"); the parser refuses it too, which is the safe direction. Anything else throws, and a
throw refuses the call (fail closed).

#### 3.9.3 The closed list

A key is **allowed** when it is (a) data that runs nothing, (b) pinned by the rule whatever its value, or (c) read only by a
command the app never runs. `HostGitConfigPolicy` holds the table key by key, from git's `Documentation/config/*.adoc` at
v2.56.0; the summary:

| Section | Allowed | Refused |
|---|---|---|
| `core` | data keys: `repositoryformatversion`, `filemode`, `bare`, `logallrefupdates`, `ignorecase`, `precomposeunicode`, `symlinks`, `autocrlf`, `eol`, `safecrlf`, `checkroundtripencoding`, `quotepath`, `checkstat`, `trustctime`, `ignorestat`, `sharedrepository`, `untrackedcache`, `splitindex`, `commitgraph`, `multipackindex`, `compression`, `loosecompression`, `packedgitlimit`, `packedgitwindowsize`, `bigfilethreshold`, `deltabasecachelimit`, `abbrev`, `sparsecheckout`, `sparsecheckoutcone`, `longpaths`, `protectntfs`, `protecthfs`, `preloadindex`, `whitespace`, `warnambiguousrefs`, `notesref`, `commentchar`, `commentstring`, `excludesfile`, `attributesfile`, `filesreflocktimeout`, `packedrefstimeout`, `fsync`, `fsyncmethod`, `fsyncobjectfiles`, `fsmonitorhookversion`, `hidedotfiles`, `fscache`, `restrictinheritedhandles`, `usereplacerefs`, `prefersymlinkrefs`, `createobject`; pinned: `fsmonitor`, `hookspath`, `editor`, `pager`, `askpass`, `sshcommand`, `alternaterefscommand`, `gitproxy`, `worktree` | `unsetenvvars`; every other `core.*` |
| `extensions` | all (git validates them itself) | — |
| `user`, `author`, `committer`, `branch.*`, `url.*` | all | — |
| `http`, `http.*` | all | the URL-scoped file keys of 3.6.3, for network calls |
| `remote.*` | `url`, `pushurl`, `fetch`, `push`, `mirror`, `skipdefaultupdate`, `skipfetchall`, `tagopt`, `prune`, `prunetags`, `promisor`, `partialclonefilter`, `proxy`, `proxyauthmethod`, `followremotehead`, `serveroption`, `lfsurl`, `lfspushurl`; pinned by the flags: `uploadpack`, `receivepack`; inert: `vcs` (helper transports are not allowed) | other |
| `credential`, `credential.*` | all (helpers are reset by the pin) | — |
| `filter.lfs` | `clean`, `smudge`, `process`, `required` (pinned, row d3) | other names under `filter.lfs` |
| `filter.<other>` | — | all |
| `diff`, `diff.<d>` | all (`external` pinned; `textconv` and `command` inert under the flags) | — |
| `merge`, `merge.<d>` | all, except as 3.9.1 says | `merge.<d>.driver` for merging calls |
| `hook`, `hook.*` | — | all, for hook-firing calls |
| `alias` | built-in names | every other name |
| `lfs`, `lfs.*` | all except as 3.9.1 says | `customtransfer.*`, `standalonetransferagent`, `extension.*` |
| `submodule`, `submodule.*` | all except as 3.9.1 says | `submodule.<n>.update` starting with `!` |
| `trailer.*` | all (inert: no automatic call passes `--trailer`) | — |
| `include`, `includeif.*` | `path` (followed and checked) | other |
| `mergetool.*`, `difftool.*`, `pager.*`, `help`, `web`, `browser.*`, `man.*`, `sendemail.*`, `instaweb` | all (never run by the app, or need a terminal) | — |
| `commit`, `tag`, `gpg`, `gpg.*`, `push`, `pull`, `fetch`, `rebase`, `rerere`, `status`, `log`, `color`, `color.*`, `column`, `advice`, `init`, `gc`, `maintenance`, `maintenance.*`, `pack`, `index`, `feature`, `protocol`, `protocol.*`, `transfer`, `receive`, `uploadpack`, `uploadarchive`, `fsmonitor`, `safe`, `worktree`, `sparse`, `splitindex`, `blame`, `notes`, `format`, `am`, `apply`, `grep`, `checkout`, `clone`, `stash`, `sequence`, `versionsort`, `reset`, `repack`, `bundle`, `trace2` | the keys git documents for them (program-naming ones are pinned: `gpg.*program`, `gpg.ssh.defaultkeycommand`, `sequence.editor`, `log.showsignature`, `merge.verifysignatures`, `*.recursesubmodules`, `gc.auto`, `maintenance.auto`) | undocumented keys in these sections |
| any section git does not define (`gitflow`, `git-town`, `hub`, `github`, `svn-remote`, editor sections) | all, while the running git is at or below the ceiling (git's commands never read them); for read-class calls, at any version | all, for hook-firing calls, when the running git is newer than the ceiling or its version is unknown ("strict", H3-D50) |

**How the app knows the git version** is 3.4: a probe per executable identity, re-run when the file changes. **Strict mode as
decided** (owner answer g, option c, 2026-11-16; H3-D50): `HostGitRepositoryGuard.admit` passes
`strict = (executable.isAboveCeiling || executable.version == nil) && verbClass != .read` to `HostGitConfigPolicy.evaluate`; the
Hydrangea gate's `verdict(forWorkTree:verbClass:executable:)` is called with `.hookFiring` and is strict on the same condition with
the SDK runner's git (3.9.7). A read-class call is never strict, so turn-end counts keep working above the ceiling. (On an unknown
version the hook-firing calls are refused by 3.4 before the check runs, so strictness matters there only for the gate.) **What the
user sees in strict mode:** a refusal names the key, and M1 adds: "This copy of git (version X) is newer than the versions Nucleic
was checked against, so Nucleic refuses settings it doesn't recognise." A later app release raises the ceiling after re-reading
git's documentation. **Who strict mode hits** (second critic, S5): every user whose app-runner git is newer than the ceiling (in
practice Homebrew's git, when the app is launched from a shell or Homebrew comes first on its `PATH`; Apple's git stays far below it),
within about twelve weeks of each git release (git's release cadence), in every repository whose config has any section git does not
define (`gitflow`, `git-town`, `hub`, `github`, an editor's section), until an app release raises the ceiling. In such a repository
ship, autoship, nvrsion edits, new chats and (through the gate) snapshots stop with M1 until then; turn-end counts, the lock
reconcile's reads and the phone's diff keep working. What reads give up: a section that a newer git starts to read and that names
a program would run for a read verb until the ceiling is raised; inside option R's read scopes repository config is not read at all,
so the turn-end reads are not exposed to it.

#### 3.9.4 Empty pins for every name it sees

For every `filter.<d>`, `merge.<d>`, `diff.<d>` and `hook.<n>` name found in any file the check read, and every `filter=` and
`merge=` name in `<C>/info/attributes` and the work tree's top-level `.gitattributes`, the rule adds empty pins (row f of 3.6.1):
`-c filter.<d>.clean= -c filter.<d>.smudge= -c filter.<d>.process= -c filter.<d>.required=false`, `-c merge.<d>.driver=`,
`-c diff.<d>.textconv= -c diff.<d>.command=`, and on git 2.54 or later `-c hook.<n>.enabled=false` (`lfs` is excluded; it has its
own pins). For every submodule name in the files it read and in the work tree's `.gitmodules` (read with
`SessionFileOpen.readRegularFile`, 64 KiB, by the same parser), it adds `-c submodule.<name>.ignore=dirty`, which beats both the
config and `.gitmodules` (V on 2.47.3; chain 23). At most 16 names; beyond that the call is refused (`includeLimit`). A name present at check time is then neutralised
without a race, including when the call is allowed (a merge driver on a non-merging call, a hook name on a read). An attacker who
wants to win the race must flip the attribute assignment and the definition together, with a name the check never saw. This
narrows the race; it does not close it.

#### 3.9.5 A refusal

The runner throws `HostGitRefusal.config(findings)` before spawn, posts notice M1 (automatic) or returns M2 through the action's
error path (explicit), and logs LOG4. The refusal repeats on every call until the setting is gone; the notice is deduplicated
(3.10).

#### 3.9.6 What the check cannot do: the race

The check reads the files; then git reads them again. A process the agent left running in the container can flip `.git/config`
between an allowed state and a refused one by atomic renames. Each check-then-spawn is then roughly a coin flip (an estimate, not a
measurement), and within a few turn ends, edits or snapshot ticks git reads the refused state once. **Once means the program ran on
the Mac as the user: arbitrary code**, which can remove its traces, plant persistence outside the repository, and defeat any later
check. The stamps (device, inode, size, modification and status-change times of every file read) are compared after git exits; a
rewrite always moves the status-change time, which a user process cannot set back, so a flip during the call is **detected
afterwards**: LOG5 logs, M5 is posted and the repository is quarantined through landing 1's quarantine until the app restarts
(3.10, H3-D42; owner answer d). Detection after the fact is not
protection and is never described as such. Whether a guest rewrite through virtiofs always moves the host's status-change time is
U (drill O11).

What removes the race: option R for the automatic reads (3.12); for the automatic writes, the stages W1 to W3 of section 7. The
pins are not affected by the race: they never read the files.

#### 3.9.7 Hydrangea's automatic paths

The SDK runner gets the pins but not the check (H3-D11). The app gates what the SDK works on: `capturableSessions()` and
`projectInputs()` (`AppStore+HydrangeaNode.swift:1745-1752`) drop sessions and projects whose work tree the check refuses (as a
hook-firing, non-merging call), and `convergenceProjects()` (`AppStore+ProjectConvergence.swift:24-27`) drops refused projects. The
check runs once per producer pass, so its race window is seconds, not milliseconds. Ship staging that the app runs through the SDK
runner (`GeneratedOutputGuard.stageAll` in `WorktreeManager.finalize` and `finalizeForShip`) is checked first by the app.
**Which git decides strict mode for SDK work** (S5): the gate's verdict takes the executable the SDK runner will use, which the app
resolves the way the SDK does (its augmented search path, filtered as 3.4) with `HostGitExecutables.git`; strict mode applies when
that git is above the ceiling or its version is unknown (the gate judges the SDK's work as hook-firing, so owner answer g's
"reads are not strict" does not relax it). On a Finder launch that is usually Homebrew's git while the app's own
runner uses Apple's, so the two can disagree (open point 10.2); each is checked against the git that will actually run.

### 3.10 What the user sees

Notices go through the existing error banner (`AppStore.lastError`, `AppStore.swift:1164`), with `lastErrorSessionID` set after
the message to the session whose worktree is affected when there is one, so the banner deep-links (H3-D19). A notice is
deduplicated per repository, kind and key set for 10 minutes. Explicit actions return the refused call's
`HostGitRefusal.description` through their existing error path (it shows that text whether the path reads `description`,
`String(describing:)` or `localizedDescription`: `errorDescription` forwards to `description`, H3-D122): the same message with "this repository" in place of the name
(the table of refusal texts below the quarantine paragraph; H3-D119). `<repository>` is the project's display name, which only
the banner text has (`AppStore.hostGitNoticeText`, part J).

| # | When | Text | Landing |
|---|---|---|---|
| M1 | the config check refused an automatic call | "Nucleic paused git in “<repository>”: its git settings name programs that would run on your Mac (<key names>). Agents can change these settings, so Nucleic doesn't run them. If you added them yourself, move them to your global git config or remove them; Nucleic checks again on the next turn." | 2 |
| M2 | the config check refused an explicit action | "Couldn't <action>: " followed by M1's first two sentences | 2 |
| M3 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | the location rule refused | "Nucleic stopped running git in “<repository>”: this chat's worktree no longer points at the project's own git folder, so its git settings could come from somewhere else. If you moved the folder yourself, run `git worktree repair` in the project; otherwise check the worktree's `.git` file." Variant for `linkBelowRoot` (third review, 3.5.1 step 5a): "Nucleic stopped running git in “<repository>”: its `.git` folder contains a link to another folder (<entry name>), so git would read and write outside the project. If you made that link yourself, replace it with the real folder; otherwise check what put it there." | 1 |
| M4 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | a fetch or push to a folder remote | "Nucleic doesn't fetch from or push to a remote that is a folder on this Mac (<remote name>). Use your terminal for this remote." | 1 |
| M5 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | the location's identity (landing 1) or a config file's stamp (landing 2) changed while git ran | "Git settings in “<repository>” changed while Nucleic was running git, which is what an attempt to slip a program past Nucleic's checks looks like. Check the repository's git settings." Plus the quarantine sentence below, which always applies (owner answer d) | 1 and 2 |
| M6 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | an LFS push with no git-lfs found | "This repository uses Git LFS, but Nucleic couldn't find git-lfs on this Mac. Nucleic didn't push, so the remote doesn't get files without their content. Install git-lfs and try again." | 1 |
| M7 | **withdrawn** under the recommended answer to question h (nothing is refused by version). Only under alternative b (design (i) of 5.8), for a git of 2.54 or later, or one whose version Nucleic cannot read, and a call that can fire a hook or write the index | "The git Nucleic found (version 2.5x) can run commands that a repository's settings define, and Nucleic can't switch them off. So Nucleic won't commit, merge, stash, push, start new chats, land nvrsion edits, take or restore snapshots, transfer, converge or materialise projects with it, and change counts may stop updating. Install a git older than 2.54 (for example Apple's, with `xcode-select --install`), or wait for a Nucleic update." For an unknown version the first sentence reads: "Nucleic couldn't tell which version of git it found, so it can't be sure that commands a repository's settings define are switched off." (Step 0's item 6: the first text named only "commit, merge, push or create worktrees", while the SDK's 75 calls stop too.) | 1, alternative b only |
| M11 | the app-owned profile could not be built or used for a repository (3.12.2: the data root lies inside an agent-writable root, the disk is full, a file could not be copied) | "Nucleic paused git in “<repository>”: it couldn't prepare the private copy of git settings it runs git with, so it didn't run git there (<reason>). Change counts, commits and new chats for this project are paused until this is fixed." | 1 |
| M11b | third review (chain 29): a staging verb refused because the repository's own `core.excludesFile` or `core.attributesFile` names a file inside another agent-writable folder (3.12.2) | "Nucleic didn't commit in “<repository>”: its git settings take the list of ignored files (or file attributes) from a file in another sandboxed folder, which agents can change, so Nucleic could commit files you meant to keep out. Move that file into the repository or name it in your global git config. Change counts keep updating." | 1 |
| M12 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | a verb that stages or checks out refused because a changed file is assigned to a filter that only the repository's own config defines (3.12.2, the required markers, row g of 3.6.1) | (reworded in the third review, the second critic's item 7) "Nucleic didn't commit or save “<repository>”: some changed files use the repository's own git filter (<filter name>), and Nucleic doesn't run programs a repository's settings name, because agents can change them. Commit those files from your terminal; to let Nucleic run this filter, define it in your global git config." The same text covers autoship's `stash`, a snapshot and a new chat's checkout | 1 |
| M13 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | third review (the first critic's G2.2.4): a verb that writes the work tree refused before it starts in a partial clone whose missing objects the profile could not fetch (3.12.4) | "Nucleic didn't <action> in “<repository>”: it is a partial clone, and the files it would need are fetched from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs this repository's own network settings). Run it from your terminal." | 1 |
| M14 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | owner question i, answered a on 2026-11-16: `stash push` refused in a repository whose index holds a submodule (3.12.4); the app's one `stash push` is integration's `stashDirt` (`WorktreeManager.swift:1098`), which ship and autoship run when the target checkout has uncommitted changes | "Nucleic didn't merge into “<repository>”: the project folder has uncommitted changes, and setting them aside in a repository with a submodule would run git inside the submodule with settings agents can change. Commit or set those changes aside from your terminal, then try again." | 1 |
| M8 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | a sandboxed project whose folder is a linked worktree, a submodule checkout, or a folder inside another repository | "“<repository>” is a linked worktree or a submodule of another repository, or lies inside another repository. Nucleic can't check its git folder, so it doesn't run git in it for sandboxed chats." | 1 |
| M10 (REWORDED, rounds 6d to 6k: current text in "Texts as built") | part K0 refused to stage (3.14) | "Nucleic didn't commit in “<repository>”: its git index lists a file outside the project or is in a form Nucleic can't check, which agents can cause. Nothing was committed or pushed. Check the repository with `git status` in your terminal." Variant for a split index: "…uses a split index, which Nucleic can't check. Run `git update-index --no-split-index` in the repository, then try again." | 1 |
| M9 | a scratch container refused (tool reply to the agent and the activity line) | "Container not created: this worktree's git pointer no longer points at the project's own git folder. Nucleic mounts only the folders it created for this project." Variants: worktree moved, root moved, nested root | 1 |

For a non-Control project, M1, M3 and M5 add: "Your own git tools (terminal, editor, shell prompt) will run these settings too.
Check this repository's git settings before using git in it." (F3.)
**As built (2026-11-26):** the rows M3, M4, M5, M6, M8, M10, M12, M13 and M14 above, and F3's sentence, are the wording of 2026-11-16 and were reworded in rounds 6d to 6k (H3-D159: no
text sends the user to a terminal or names a command for the user). The F3 sentence is now, for a non-Control project, "Your own git tools would run programs that this repository's settings and
hooks name, and agents can change those; that includes a shell prompt that shows the git status of the folder it is in. Don't use your own git in this repository." The current wording of
each is in the second table of "Texts as built", after the refusal texts below.

**Quarantine starts in landing 1** (second critic, S6; H3-D42). Landing 1's after-call check (3.5.4: `commondir`, the identities of
`C`, `T` and `W`) and the comparison in the two write paths (parts H and K0) are its only answer to the races it leaves open, and the
`W` swap copies files out. So landing 1 builds the quarantine as the owner answered question d (option a, 2026-11-16: until the
app restarts): a detected change adds the repository's key (`HostGitProfile.repositoryKey`, 16 hex digits; H3-D118) to `HostGitQuarantine` (in memory, part B), and from then on the app
runner refuses every call whose location has that common directory with `HostGitRefusal.quarantined` before spawning, until the
app restarts; M5 gains its quarantine sentence, "Nucleic has stopped running git in this repository until you restart it." and
LOG6 logs. Reads are refused too, option R's included: a detected change may mean a program already ran, so counts stop. There is
no button to lift it; a release button (option c) is a later change if the soak's LOG6 count shows false positives. Landing 2's
stamp check feeds the same set. The SDK runner does not consult the set in landing 1, so
snapshots and convergence of a quarantined repository go on until landing 2's data-source gate (part N) also drops quarantined
items.

**Refusal texts (`HostGitRefusal.description`, part A; H3-D119; `errorDescription` forwards to it, H3-D122).** Part A holds only the case and an 8-digit hash, so every text
says "this repository" (or "the project folder") where the banner says “<repository>”, and none contains a path, a hash, a URL,
a value or a key name. No part substitutes the display name into this text later: the name appears only in the banner, which part J
writes with `AppStore.hostGitNoticeText(_:projectName:isNucleicControlled:)` from a `HostGitNotice`, finding the project by the
notice's `commonDirectory` (never by the hash, which is short and not unique by design). The only strings taken from the case are
fixed by the app: a `HostGitLocationRefusal`'s raw value, a fixed phrase per `HostGitProfileFailure`, and `flag` or `argument`,
which part A shows in backticks only when it is at most 40 characters of ASCII letters, digits, `-` and spaces (otherwise the
text says "that option" or "this command"); `HostGitProfile.refusedArgument(in:)` returns an entry of its own fixed table (the
verb phrase or the flag as listed, without a caller's value), never a caller's byte, and the runner (R2) passes
`shallowWriteInProfile` the entry of `HostGitProfile.shallowWritingFlags` that matched, without its `=value`. Explicit actions add nothing in front of it.

| Case | `description` (from message) |
|---|---|
| `location(.pointerMismatch, _)`, `location(.gitEntryNotRegular, _)` | (M3) "Nucleic stopped running git in this repository: <raw value>, so its git settings could come from somewhere else. If you moved the folder yourself, run `git worktree repair` in the project; otherwise check the worktree's `.git` file." |
| `location(.linkBelowRoot, _)` | (M3's variant, without the entry name) "Nucleic stopped running git in this repository: an entry inside the repository's git folder is a link, so git would read and write outside the project. If you made that link yourself, replace it with the real folder; otherwise check what put it there." |
| `location(.unsupportedLayout, _)` | (M8) "Nucleic didn't run git in this repository: the project folder is a linked worktree or a submodule checkout, or lies inside another repository. Nucleic can't check its git folder, so it doesn't run git in it for sandboxed chats." |
| `location(.noRepository, _)` | (new) "Nucleic didn't run git: no repository was found where one is expected, and the folder lies inside a sandboxed folder, so Nucleic doesn't look further up. Check that the project folder still holds its repository." |
| `gitLFSMissing` | (M6 and its variant, 3.11, in one text, because the case carries no reason) "Nucleic didn't push: this repository uses Git LFS, and Nucleic couldn't use git-lfs for it (git-lfs isn't installed on this Mac, or the repository's Git LFS server is a folder on this Mac, which Nucleic doesn't contact). Pushing without it would leave the remote with files missing their content. Install git-lfs, or push from your terminal." The banner keeps M6 and its variant apart: the notice's `detail` is `endpoint` for the variant |
| `quarantined(_)` | (M5 with its quarantine sentence) "Nucleic has stopped running git in this repository until you restart Nucleic: its git settings changed while Nucleic was running git, which is what an attempt to slip a program past Nucleic's checks looks like. Check the repository's git settings, then restart Nucleic." |
| `profileUnavailable(f, _)`, `f` not `.excludesOutsideRepository` | (M11's first sentence) "Nucleic paused git in this repository: it couldn't prepare the private copy of git settings it runs git with, so it didn't run git there (<reason>)." with `<reason>` by `f`: `dataRootExposed` "Nucleic's data folder is inside a sandboxed folder"; `unreadableConfig` "the repository's git settings couldn't be read"; `unknownExtension` "the repository uses a git extension Nucleic doesn't know"; `buildFailed` "the copy couldn't be written; the disk may be full"; `unwritableEntry` "a git setting couldn't be copied safely"; `tooManyFilters` "the repository defines more than 16 git filters" |
| `profileUnavailable(.excludesOutsideRepository, _)` | (M11b) "Nucleic didn't commit in this repository: its git settings take the list of ignored files (or file attributes) from a file in another sandboxed folder, which agents can change, so Nucleic could commit files you meant to keep out. Move that file into the repository or name it in your global git config. Change counts keep updating." |
| `shallowWriteInProfile(flag:)` | (new) "Nucleic didn't run git with `<flag>`: that option rewrites the repository's record of a shallow clone, which Nucleic can't do safely through its private copy of the git settings. Run it from your terminal." |
| `verbRefusedInProfile(argument:)` | (new) "Nucleic didn't run `git <argument>`: Nucleic runs git with a private copy of the repository's settings, and this command can't run faithfully that way. Run it from your terminal." |
| `partialCloneWrite(_)` | (M13, with "change files" for `<action>`, which the case does not carry) "Nucleic didn't change files in this repository: it is a partial clone, and the files it would need are fetched from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs this repository's own network settings). Run this from your terminal." |
| `stashWithGitlink(_)` | (M14) "Nucleic didn't merge into this repository: the project folder has uncommitted changes, and setting them aside in a repository with a submodule would run git inside the submodule with settings agents can change. Commit or set those changes aside from your terminal, then try again." |

`shallowWriteInProfile` and `verbRefusedInProfile` have no banner (no notice kind): the app never runs those forms, so they reach
only an error path. M1, M2 and landing 2's `config` case are not built (H3-D57).

**Texts as built, M36 to M96 (rounds 6f to 6k), and the older texts those rounds changed.** The table below is the text **as it stands in the code at `refs/nucleic-recovery/h3-6k-suites`**
(`a6b783ccc3`: round 6k as tested; rounds 6i to 6k are on the session branch only, not committed). **The second as-built pass added M97 and M98 and a note on M69b below, quoted at `h3-final-source` (`6abe5ca6e3`); no other row was re-read after round 6k, and the code of rounds 6l and 6l's correction changed no other text.** Where a round plan's sentence and the code differ, the code is the last word and is quoted.
`<repository>` is the subject (“<display name>” in a banner, "this repository" in a refusal's description); `<…>` is a value the app fixes or checks; `P` is not used any more
(H3-D159 deleted the user's commands). A text built through `withAgentRoute` (H3-D175) shows, for a project whose chats run on the Mac, only its first sentence and M68 (or, for a folder outside every
agent-writable folder, M96); the table gives the whole text. **Last changed** names the round that last changed the sentence; a number with a prime is the plan's mark for a reworded text. M42 is not used; **M85
does not exist**; M50 is deleted (H3-D159). M15 to M35 belong to rounds 4 to 6e and are not recorded in this document (see the report of this pass); those of them that rounds 6g to 6k changed are in the second table.

| # | When, and where shown | Text | Last changed |
|---|---|---|---|
| M36 | a commit-making call in a non-exempt location, the user's global config holds an `includeIf "hasconfig:…"` or `"onbranch:…"` section (`signingSkipped`, detail `conditional-include`; banner) | "Your global git config includes a file only for some repositories (an `[includeIf "hasconfig:…"]` or `[includeIf "onbranch:…"]` section). In <repository>, a repository agents can change, Nucleic reads your settings without the repository's own: a `hasconfig:` section never matches this repository's remotes there, and an `onbranch:` section follows the branch checked out there, which agents can change. So that file's settings, such as a signing key, may not apply to Nucleic's commits there as you intend. To make that choice yours, use an `[includeIf "gitdir:…"]` section for this folder instead." | 6g (H3-D133 revised) |
| M37' | the resolver could not read, or found too large, a file it checks in the git folder (`unreadableState`) | "Nucleic didn't run git in <repository>: a file in the repository's git folder that Nucleic checks before running git couldn't be read, or is much larger than git makes it in normal use. Nucleic runs no git there until that changes. In Finder, open the project's folder, press Shift-Command-Period to show hidden items, and open the `.git` folder: check with Get Info that you can read it and the files in it, and look for a very large file, such as `FETCH_HEAD`, a file in `logs`, or one in `rebase-merge`, `rebase-apply` or `sequencer`. `FETCH_HEAD` can be deleted (git writes it again at the next fetch); for any other file, ask the agent of one of this project's chats to remove it. Then try again." | 6k (H3-D220; modifier order, integration 6f) |
| M38 | a git read without the profile in a repository inside a root did not answer within 30 seconds (`readTimedOut`) | "Nucleic stopped a git read in <repository>: git didn't answer within 30 seconds, and in a repository agents can change Nucleic doesn't wait longer. A setting in the repository's git config may be the cause (for example an include of a file that never finishes reading), or the disk was slow. Look at the `config` file in the repository's `.git` folder with a text editor, then try again." | 6g (H3-D133 revised) |
| M39 | a clone into a root on another disk than the data folder (`cloneAcrossVolumes`) | "Nucleic didn't make the clone: its destination lies inside a folder agents can change, on another disk than Nucleic's data folder. Nucleic makes such a clone in its own data folder first and moves it into place when git has finished, which can't be done across disks. Choose a destination on the same disk as Nucleic's data folder (usually the disk of your home folder), or one outside the folders agents work in." | 6f |
| M40 | the recovery list's actions | titles "Acknowledge", "Restore Branch", "Release"; Acknowledge confirmation title "Mark this item as settled?"; Release confirmation title "Release the kept commits?", message "Nucleic releases the refs that keep this branch's commits. They are then commits no branch holds, which git deletes in a later cleanup. Nothing else is changed."; failure "Nucleic couldn't do that. The item may have changed since it was listed; restart Nucleic to list it again." | 6f |
| M40 (Discard warning) | Discard of a record a newer build wrote | "This record was written by a newer version of Nucleic, which may still need it to finish its operation. Discard it only if you no longer use that version: Nucleic removes the record and won't try to finish that operation. That changes no branch and no file of yours; changes that operation set aside stay in the repository's stash list, and the agent of one of this project's chats can bring them back." | 6j (H3-D189: "in its sandbox" dropped) |
| M41 | the Remotes card | "SSH over cloudflared applies only to sandboxed projects; turn the sandbox on to use it." | 6f |
| M43 | a delete or move refused because the remembered roots could not first be made durable | "Nucleic didn't <remove or move> <project>: it couldn't first save, in its own data folder, that this project's folders are ones agents can write (the disk may be full, that folder can't be written, or it isn't one Nucleic can trust, which a banner then says). Nothing was changed. Try again; if it keeps failing, check the free space and the permissions of Nucleic's data folder." | 6f |
| M44a | a move completed, the project's record unreadable afterwards | "Moved to <new>, but Nucleic couldn't read the project's record afterwards, so it kept the original at <old> as well. The chats use the new copy. Once the project shows its new place, you can delete the original." | 6g |
| M44b | a concurrent save put the old place back and the new place could not be set again | "Moved to <new>, but a settings change saved during the move put the project's old place back, and Nucleic couldn't set the new place again, so it kept the original at <old> as well. The chats use the new copy; don't delete either folder until the project shows its new place." | 6g |
| M44c' | the project's row was removed while it moved | "Moved to <new>, but the project was removed from Nucleic while it moved, so Nucleic kept the original at <old> as well. Any of its chats still listed use the new copy. Move a folder to the Trash only when you no longer need its chats' work." | 6i |
| M44d' | the project's row named a third place | "Moved to <new>, but the project's place was changed to another folder while it moved, so Nucleic kept the original at <old> as well and left the project's place as it is now. The project's chats use the new copy at <new>: don't move it to the Trash while you keep those chats. Check where the project points; once you no longer need the original, move it to the Trash." | 6i |
| M45 | a commit signed with the key of the user's own address while the project's committer address differs (`signingSkipped`, detail `pinned-identity`) | "Nucleic signs its commits in <repository> with the key of the email address your own git config gives for this folder, but each commit carries the name and email address this project's own git config names, which agents can change in a project like this. So a commit can carry your signature next to an identity you didn't choose, and if you have no key for that address of yours, the commit fails. To choose which of your keys signs here, set `user.email` (and `user.signingKey`) for this folder in your own git config with an `[includeIf "gitdir:…"]` section; the identity the commits carry stays the project's own while its git config names one." | 6h |
| M46a | a move whose git worktree list could not be read in the form checked | "Nucleic didn't move <project>: it couldn't read git's list of the project's worktrees in the form it checks, so it couldn't repair their links after the move. Nothing was moved." (since H3-D165 the list is no gate: **the text has no caller in the code**) | 6g (withdrawn in effect, 6h) |
| M46b | a recorded worktree folder does not open as a plain folder | "Nucleic didn't move <project>: one of its chats' worktree folders isn't a plain folder Nucleic can open (a link, or something else in its place), so its link couldn't be repaired safely after the move. Nothing was moved; check the project's worktree folders, then try again." | 6g |
| M46c'' | after a complete move, recorded worktrees could not be relinked | one chat: "Moved to <new>, but Nucleic couldn't relink the worktree of the chat “<title>” to the moved project: git's record of it in the project's `.git` folder couldn't be found or read. That chat can't use git any more; its files are still in its worktree folder, and removing the chat in Nucleic removes them too."; several: "…the worktrees of the chats “a”, “b” and “c” …" (more than three: "“a”, “b”, “c” and 2 more"); no titles: the count-only form ("one of its chats' worktrees", "<n> of its chats' worktrees") | 6j (the joined form; titles bounded at 60) |
| M46d | the project folder did not open as a plain folder | "Nucleic didn't move <project>: its folder couldn't be opened as a plain folder (it may be a link, or something else may be in its place). Nothing was moved." | 6h |
| M47 | appended after one space to a set-up's failure when a leftover could not be confirmed as the set-up's own | "Nucleic left “<path>” in place: it couldn't confirm that it holds only what this set-up made, or couldn't remove it. Check it, and move it to the Trash if you don't need it." | 6h |
| M48 | the Remotes card of a project inside an agent-writable root | "In this project Nucleic's own git doesn't use the repository's own push URLs or URL rewrites (`pushurl`, `insteadOf`, `pushInsteadOf`, `lfs.pushurl`), because agents can change them: it fetches and pushes with the first URL shown here and the rules in your global git config. Git LFS files can still go elsewhere: to the Git LFS server that the repository's settings or the project's `.lfsconfig` file name, if they name one." | 6h |
| M49a | the journal folder itself unreadable | "Nucleic can't read the folder that holds its records of interrupted git operations in this repository (<reason>), so its git operations here wait. It is the item named `nucleic-operations` in the repository's `.git` folder. If you didn't make it that way, move that one item to the Trash: in Finder choose Go ▸ Go to Folder…, go to the repository's `.git` folder, and drag `nucleic-operations` to the Trash (if it is a link, Finder moves the link, not the folder it points to). Then restart Nucleic. Records of interrupted operations in it are then lost; changes they set aside stay in the repository's stash list." | 6h |
| M49b | an entry that could not be read changed after it was listed | "A record of an interrupted git operation in this repository couldn't be read, and it changed after Nucleic listed it, so Nucleic offers no action for it now. Restart Nucleic to list it again." | 6g |
| M49c | as M49b, a record of a newer build | "A record of an interrupted git operation in this repository, written by a newer version of Nucleic, changed after Nucleic listed it, so Nucleic offers no action for it now. Restart Nucleic to list it again." | 6h |
| M50 | (was: the "from your terminal" sentence) | **deleted** | 6h (H3-D159) |
| M51'' | a profiled `remote` or `config` call's change could not be kept in `<C>/config` (`settingsChangeNotSaved`) | "Nucleic didn't save this change to the repository's git settings, or saved only part of it: they changed while git ran (an agent or another git program wrote the same setting), or Nucleic couldn't lock them in time, so Nucleic kept what is there now. Ask the agent of one of this project's chats to show you the setting, then try again. If the change renamed or removed a remote, git had already moved or removed that remote's branches." | 6j |
| M52 | the recovery action for a stopped rebase with an autostash | button "End Rebase" | 6h |
| M53 | the clone's destination already exists | "Can't clone: “<destination>” already exists. If it is an empty folder that a clone which didn't finish left behind, Nucleic removes it at its next start when it can confirm it made it; otherwise move it to the Trash if you don't need it." | 6h |
| M54 | the clone's destination could not be reserved (git-style stderr) | "fatal: Nucleic couldn't create the destination folder for the <clone or init> (<strerror>); nothing was downloaded" | 6h |
| M55 | a move into a folder agents can change | "Nucleic didn't move <project>: the destination lies inside a folder agents can change, and Nucleic copies a project there by path, which an agent could redirect. Choose a destination outside the folders agents work in." | 6h |
| M56 | Build/Run confirmation, title | `.build`: "Build on your Mac with this folder's own commands?"; `.run`: "Run on your Mac with this folder's own commands?" | part K (6i) |
| M57'' | Build/Run confirmation, message | "Agents can change every file in this folder, including the files Build and Run take their commands from (such as Makefile or package.json) and the programs those commands start. Nucleic runs the command on your Mac, outside any sandbox, with your rights and with your Managed Git credential if you set one up. Continue only if you have looked at what agents changed in this folder." + a blank line + "Command (from the folder's own files): <command, bounded data, 160>" | 6k (the owner's choice, "outside any sandbox") |
| M58 | the confirming button | "Build" or "Run" (the other button is "Cancel", the Return default since H3-D201) | part K |
| M59 | `copy_artifact` refused because the chat's working folder did not open as the folder Nucleic set up (returned to the AGENT as `{"ok":false,"message":…}`) | "This copy was not made: Nucleic could not open this chat's working folder as the folder it set up, so it cannot be sure where the file would land. Nothing was copied. Tell the user that copy_artifact refused because of the chat's working folder, and do not retry the call." | part K |
| M60 | the `copy_artifact` card's title | "Copy artifact: <name, bounded data, 80>" | part K |
| M61 | to the agent, a stopped copy | "The copy was stopped before it finished; nothing was copied." | part K |
| M62 | attachments, after the store's prefix "Attaching files failed: " | "Nucleic didn't attach the files: in this chat's working folder, `.nucleic` or the `attachments` folder inside it is not a plain folder (it may be a link an agent made), so the files could land somewhere else. The message was sent without them. Ask the chat's agent to replace it with a plain folder, then attach the files again." | 6j (M62') |
| M63 | a warning: `.mcp.json` not read | "Nucleic didn't read `.mcp.json` in “<folder>”: it is not a plain file Nucleic can read safely (it may be a link, a pipe or a folder, or larger than 1 MB), so its MCP servers are not offered. If an agent made it that way, ask the chat's agent to replace it with a plain file." | 6j (M63') |
| M64 | to the agent, the Obsidian vault inside an agent folder | "Nucleic doesn't read or write this vault's files directly: the vault lies inside a folder agents can change, where Nucleic can't make sure a file stays inside the vault. Use the vault through the Nucleic Obsidian bridge while Obsidian is open, or ask the user to keep the vault outside the folders agents work in." | part K |
| M65 | appended (leading space) to the host-execution caption in Settings | " While it is off, every copy_artifact request from a sandboxed chat (an agent copying one file from your Mac into its folder) asks you first, also in Auto." | part K |
| M66 | appended to the project's host-execution caption | " While this is off, every copy_artifact request asks you first, also in Auto." | part K |
| M67 | the sentence after every agent command (`agentSandboxReason`) | "The agent runs it inside the project's sandbox, not with your rights, so the repository's settings and hooks can't start programs on your Mac; what it changes in the repository changes the project's folder on your Mac too." (always right after the fixed words "to run this in its sandbox: ") | 6i |
| M68 | the tail of a withheld agent route (a project whose chats run on the Mac) | "This project's chats run on your Mac without a sandbox, so Nucleic doesn't name a git command for them to run here. To have one of its chats fix this in a sandbox, turn the project's sandbox on in the project's settings, then try again: Nucleic then names the step." | 6i |
| M69 | the staged convert's rename failed | "Convert to Nucleic Control failed, and the original was left untouched: Nucleic couldn't move its copy of <project> into Nucleic Control (<reason: "a folder of that name appeared in Nucleic Control meanwhile" or strerror>). The copy Nucleic made in its own data folder is removed now or at Nucleic's next start." | 6i |
| M69b | the convert failed before anything was copied | "Nucleic didn't convert <project> to Nucleic Control: it couldn't prepare its copy in its own data folder (<reason>). Nothing was copied, and the project stays where it is." | 6j |
| M70 | a move stopped because a container did not stop | "Nucleic didn't move <project>: the sandbox of one of its chats, or of a project around it, didn't stop when Nucleic asked, and it could still change the files while they are copied. Nothing was copied or moved. Try again in a moment; if it keeps happening, restart Nucleic first." | 6i |
| M71 | the convert's staging folder on another disk than the control base | "Nucleic didn't convert <project> to Nucleic Control: Nucleic makes the copy in its own data folder first and moves it into Nucleic Control in one step, which works only when both are on the same disk, and here Nucleic's data folder is on another disk than your home folder. Nothing was copied, and the project stays where it is." | 6i |
| M72' | End Rebase confirmation, title | "End the stopped rebase in the chat “<title, bounded data, 60>”?"; with a blank title: "End the stopped rebase in this chat?" | 6j |
| M73 | End Rebase confirmation, message (buttons "End Rebase" and "Cancel") | "Nucleic ends the rebase in the folder “<last component of the chat's folder>” without bringing back the changes git set aside (they stay in the repository's stash list) and points the folder back at its branch. No file in the folder changes; the chat's agent can then resolve or undo what the rebase left." | 6i |
| M74' | End Rebase refused (also the list view's text when no target was found) | "Nucleic didn't end the rebase: the folder this item names is not a chat worktree Nucleic set up for this branch, or the rebase in progress there is no longer the one this item describes. Nothing was changed. Choose Acknowledge to remove the item; the chat's agent can end its own rebase." | 6j |
| M75' | the rebase ended, HEAD not put back | "Nucleic ended the rebase (the set-aside changes are in the repository's stash list), but couldn't put the folder back on its branch: <reason, escaped, 2000>. The chat's agent can switch it back." | 6j |
| M76 / M76b | the rebase ended but the item could not be marked settled | M76: "Nucleic ended the rebase, but couldn't mark this item as settled. Choose Acknowledge, or restart Nucleic."; after M75' the joined form M76b: " Nucleic also couldn't mark this item as settled: choose Acknowledge, or restart Nucleic." | 6j |
| M77' | End Rebase on a record with no usable branch | "Nucleic didn't end the rebase: this item names no branch Nucleic can point the folder back at, so ending it would leave the folder on no branch. Nothing was changed. The chat's agent can end the rebase." | 6j |
| M78 | tooltip of a chat's Git menu | "Merge this chat's work, open a pull request, or show its folder" | 6i |
| M79' | the row of an End Rebase item | "A ship's rebase of <source branch, escaped, 60> stopped in its chat's folder with changes set aside. End Rebase ends it without bringing them back (they stay in the repository's stash list) and puts the folder back on its branch; the files stay as they are for the chat's agent." | 6j |
| M80' | Acknowledge's confirmation message for an End Rebase row (M86 for every other row) | "Nucleic stops holding up git operations for this item and won't offer End Rebase for it again. The rebase stays stopped in the chat's folder until the chat's agent ends it." | 6j |
| M81' | `outputTooLarge` | "Nucleic didn't use the result of a program it ran for this repository: the program printed more than Nucleic reads in one call. If that program was changing the repository, some or all of its change may be in place although Nucleic reports a failure. Ask the agent of one of this project's chats to look at the repository before you try again." | 6j |
| M82 | the carried-patch note | "Your uncommitted changes couldn't be applied here — they're saved as `.nucleic/carried-changes.patch` in this worktree. Ask this chat's agent to apply it." | 6i |
| M83 | `GitError`'s description | `commandFailed`: "git reported: “<stderr, escaped, at most 300 code points>”" (empty stderr: "git stopped with status <n> and gave no reason"); `timedOut`: "git didn't finish in time"; `spawnFailed`: "git couldn't be started"; `notAGitRepo`: "this folder is not a git repository"; `baseResolutionFailed`: "git couldn't find the base: git reported: “…”"; `dirtyTree`: "the folder has uncommitted changes"; `worktreeExists`: "a worktree already exists there". `debugDescription` keeps the full form for logs. | 6i (H3-D181) |
| M84a, b, c | the Terminal panel before a shell starts, in a chat inside an agent-writable root | title "This chat's terminal isn't started"; detail "Agents can change this folder, including the git settings a shell prompt reads. Start the terminal only when you need it."; button "Start Terminal" | 6i |
| M86 | Acknowledge's confirmation message | "Nucleic stops holding up git operations for this item and won't try to finish it. Nothing in the repository is changed. To see the repository's state first, ask the agent of one of this project's chats to show it to you." | 6i |
| M87 | `quarantined` (the refusal's text) | "Nucleic has stopped running git in this repository until you restart Nucleic: its git settings changed while Nucleic was running git, which is what an attempt to slip a program past Nucleic's checks looks like. Ask the agent of one of this project's chats to show you the repository's git settings, then restart Nucleic." | 6i |
| M87b | M5's banner (`identityChanged`) | "Git settings in <repository> changed while Nucleic was running git, which is what an attempt to slip a program past Nucleic's checks looks like. Ask the agent of one of this project's chats to show you the repository's git settings. Nucleic has stopped running git in this repository until you restart it." (+ the own-tools sentence for a non-Control project) | 6i |
| M88 | a move completed but the original could not be removed | "Moved to <new>, but the original at <old> couldn't be removed: <reason, escaped>. Nucleic no longer uses it; move it to the Trash when you no longer need it." | 6i |
| M89 | a branch deletion with empty stderr | "git couldn't delete the branch and gave no reason." | 6i |
| M90'' | the row of an End Rebase item with no recorded chat | "A ship's rebase of <source branch, escaped, 60> stopped with changes set aside in a folder that isn't the folder of one of this project's chats, so Nucleic offers no action for it. If it is the project's own folder, ask the agent of one of this project's chats to end the rebase there; then choose Acknowledge to remove the item." | 6k (the owner's choice) |
| M91 | a ship stopped before the rebase because the chat's branch moved (`HostGitChatBranchMoved`) | "Nucleic didn't ship this chat's work: its branch changed after Nucleic read it (its agent may have committed meanwhile), so Nucleic didn't rebase it. Nothing was rebased or merged. Ship again when the chat is ready." | 6j |
| M92 | attachments, the first open of the chat's folder failed | "Nucleic didn't attach the files: this chat's working folder isn't the plain folder Nucleic set up (it may be reached through a link), so the files could land somewhere else. The message was sent without them. If an agent moved or replaced the chat's folder, ask it to put the folder back, then attach the files again." | 6j |
| M93a, b, c | attachments, after "Could not write the attachment: " | "the working folder is missing"; "the file name was already taken"; "the attachment could not be created" (words unchanged, moved to `HostWriteTexts`) | 6j |
| M94 | the editor, for an item that is not a regular file | "This item isn't a regular file, so the editor doesn't open it." | 6j |
| M95 | the Terminal panel's start dialog, title (the message is `hostGitOpenTerminalWarningText`) | "Start a terminal in this chat's folder?" | 6j |
| M96 | the tail of a refusal whose folder lies outside every agent-writable folder (it carries the route key) | "This folder lies outside every folder Nucleic shares with a chat's sandbox, so Nucleic doesn't name a git command for an agent to run here. If the folder belongs to one of your projects, move it back inside that project's folder, or add it to Nucleic as a project, then try again." | 6k (H3-D216) |
| M97 | **new number (second as-built pass; the text itself is H3-D170's, 6h): the `lastError` of an End Rebase that failed** (`GitRecoveryText.endRebaseFailureText`). The reason is git's own stderr (bounded at 300 code points, H3-D221), or the hardened runner's refusal text, or the error's description (the app's own refusals bounded at 2000), escaped; **round 6l added the arm for a cancellation** | "Nucleic couldn't end the rebase: <reason>"; for a cancelled operation the reason is "the operation was cancelled", so the whole text is "Nucleic couldn't end the rebase: the operation was cancelled" (before round 6l the reason of a cancellation was the Swift dump `CancellationError()`; the phrase is the product's existing words for a cancelled git operation, Z6i-8's `endedHeadNotRestored` reason) | 6l (RK3-3; the colon before the reason, so the lower case is right) |
| M98 | **new number (second as-built pass): the move's failure banner** (`AppStore.moveFailedText(_:)`, used at the three move-failure sites: the destination could not be created before the copy, the copy failed, the repair or the verify failed). The reason is `moveFailureReason(error)`: the words of the failure, escaped and bounded at 300, never a Swift dump; **round 6l gave a `CancellationError` the words "the operation was cancelled", and the 6l correction (review RL-5) capitalised their first letter in this sentence** | "Move failed; the original was left untouched. <reason>"; for a cancelled move: **before the correction** "Move failed; the original was left untouched. the operation was cancelled" (round 6l), **after it** "Move failed; the original was left untouched. The operation was cancelled" (the spelling "cancelled" is kept; the move flow's own word is "canceled", an owner wording nit; every other reason is composed byte for byte as before). The other move banner, "Move failed saving the project; the original was left untouched. <error>" (a raw error, pre-existing), is not changed (section 10, item 79) | 6l correction (the one user-visible text the correction changed) |

**Texts of round 6l and of its correction (second as-built pass; quoted from the code at `refs/nucleic-recovery/h3-final-source`, `6abe5ca6e3`).** Round 6l planned no new user-visible text, and added none: H3-D227 refuses with the existing note and M82. What changed is the way a cancelled operation's reason is worded in three places: **(a) M97**, End Rebase's banner, got the arm "the operation was cancelled" (round 6l; the
reason after a colon, lower case); **(b) M98**, the move banner's sentence, got the same words in round 6l and, in the correction, a capital letter: "Move failed; the original was left untouched. the operation was cancelled" became "Move failed; the original was left untouched. The operation was cancelled" (the only text the correction changed; M98 and M97 had no number in the first pass, which listed M36 to M96); **(c) M69b**'s `<reason>` (inside parentheses, lower case) can now be "the operation was cancelled", so
a cancelled staging of a convert reads "Nucleic didn't convert <project> to Nucleic Control: it couldn't prepare its copy in its own data folder (the operation was cancelled). Nothing was copied, and the project stays where it is." (the M69b row above is unchanged; its reason is `moveFailureReason`'s words, or a `strerror` phrase). The correction did not touch `moveFailureReason` or the End Rebase arm, because the same phrase stands after a colon, inside parentheses and after a full stop: `moveFailedText` composes the move sentence and
capitalises the first letter only for a `CancellationError` (`AppStore.swift` at the final ref: `moveFailureReason` 9576, `moveFailedText` 9599, its three call sites 9281, 9341 and 9409; `AppStore+GitRecovery.swift` `endRebaseFailureText`). The brief of round 6l and the first pass of this document said such a text would say "canceled"; it says "cancelled" (Z6i-8's spelling, kept). **Log values, not user texts:** the carried patch's refusal reasons `prefix` (unchanged) and `nonascii-link` (round 6l, H3-D227) in the line `hostgit.carry.paths refused=1 reason=<…>`.

**Withdrawn or dead.** **M8b'** (the banner wording of M8 that round 6k changed to "for this project's chats") is **dead code**: `HostGitNoticeTexts.text` answers `unsupportedLayout` first with the location text below, so the wording in `AppStore+HostGit.swift` is never shown; its proof row `k-m8` is dropped and the wording is to be deleted. **M46a** has no caller since H3-D165 (the text stays in the source). **M50** is deleted (H3-D159). **M42** was never used; **M85** was never written. **M1, M2** are not built (H3-D57). **M7** is withdrawn (this section's table).

**Texts of older numbers that rounds 6g to 6k changed** (the table of 3.10 above is the wording of 2026-11-16; where this table has the number, this table is current). The agent-route texts are built through `withAgentRoute` and
show only their first sentence for a project whose chats run on the Mac.

| # | When | Text (as in the code at `h3-6k-suites`) | Last changed |
|---|---|---|---|
| M3 (pointer) | the worktree's pointer does not name the project's own git folder (`pointerMismatch`, banner `pointer-mismatch`) | "Nucleic stopped running git in <repository>: this chat's worktree no longer points at the project's own git folder, so its git settings could come from somewhere else." + "If you moved the project's folder yourself, or the chat's `.git` file was changed, ask the agent of one of this project's chats, working in the project's own folder, to run this in its sandbox: `git worktree repair`." + M67 + " If you moved or renamed the chat's own folder, move it back where it was: that repair doesn't find a chat folder that moved." (the refusal's description says "<raw value>" in place of the first sentence's cause; the banner for an unknown code says "either this chat's worktree no longer points at the project's own git folder, or that git folder holds something Nucleic doesn't accept (a link, a shared object store, or an unexpected file)"; for a non-Control project the own-tools sentence follows) | 6j (M3'') |
| M3 (entry, link) | `gitEntryNotRegular`; `linkBelowRoot` | "Nucleic stopped running git in <repository>: <raw value>, so its git settings could come from somewhere else. If you made it yourself, replace it with the `.git` file or folder git made; otherwise ask the agent of one of this project's chats what put it there."; "…: its git folder holds a link, or a file of a kind or name git doesn't write there, which Nucleic doesn't accept in a repository agents can change. Nucleic runs no git there until it is removed: if you made it yourself, replace it with a real folder or file; otherwise ask the agent of one of this project's chats what put it there." | 6i |
| M3 (init, clone) | a refused `init` or `clone` in a root | `init`: "Nucleic didn't set up a git repository in this folder: it lies inside a folder agents can change and isn't as Nucleic left it (a `.git` entry Nucleic didn't make, or a link on the way to it), so git could take its settings from somewhere else. If you put it there yourself, move that `.git` entry or link to the Trash (in Finder, press Shift-Command-Period to see hidden items such as `.git`; Finder moves a link, not what it points to) and try again; otherwise ask the agent of one of this project's chats what put it there. Moving a `.git` folder to the Trash removes that repository's history from this folder (it stays in the Trash until you empty it)."; `clone`: "Nucleic didn't clone into that folder: it lies inside a folder agents can change, and the destination already exists or the way to it isn't made of plain folders. Choose a new destination and try again." | 6i |
| M4 | a fetch or push to a folder remote | "Nucleic doesn't fetch from or push to a remote that is a folder on this Mac (<remote name>): that folder's own git settings and hooks would run. Use an https or ssh address for this remote." | 6h |
| M5 | the identity of the location changed while git ran | M87b (banner); the refusal's text is M87 | 6i |
| M6 | an LFS push with no git-lfs found | banner: "This repository uses Git LFS, but Nucleic couldn't find git-lfs on this Mac. Nucleic didn't push, so the remote doesn't get files without their content. Install git-lfs on this Mac, outside the folders agents work in, and try again."; variant `endpoint`: "This repository uses Git LFS, but its Git LFS server is not one Nucleic contacts (a folder on this Mac). Nucleic didn't push, so the remote doesn't get files without their content. Give the repository a Git LFS server with an https or ssh address, then try again."; the refusal's one text: "Nucleic didn't push: this repository uses Git LFS, and Nucleic couldn't use git-lfs for it (git-lfs isn't installed on this Mac, or the repository's Git LFS server is a folder on this Mac, which Nucleic doesn't contact). Pushing without it would leave the remote with files missing their content. Install git-lfs on this Mac, outside the folders agents work in, and try again; if the Git LFS server is a folder on this Mac, give the repository a Git LFS server with an https or ssh address." | 6h |
| M8 | a sandboxed project whose folder is a linked worktree, a submodule checkout, or inside another repository (`unsupportedLayout`; the text shown is the location refusal's) | "Nucleic didn't run git in <repository>: the project folder is a linked worktree or a submodule checkout, or lies inside another repository, and Nucleic treats it as a folder agents can change (its sandbox is on, or its settings were once saved with a sandbox setting). Nucleic can't check where its git settings come from, so it doesn't run git in it. Add the main repository's own folder as the project instead." | 6d |
| M10 | part K0 refused to stage | default: "Nucleic didn't commit or save changes in <repository>: its git index lists a file outside the project or is in a form Nucleic can't check, which agents can cause. Nothing was committed, saved or pushed. Ask the agent of one of this project's chats to look at that index."; split index: "Nucleic didn't commit or save changes in <repository>: it uses a split index, which Nucleic can't check." + "Ask the agent of one of this project's chats to run this in its sandbox: `git update-index --no-split-index`. " + M67 + " Then try again."; locked: "…: another git command was using its git index. Nothing was committed, saved or pushed. Try again in a moment." | 6i |
| M12 | a staging verb refused: a changed file uses a filter only the repository's config defines | "Nucleic didn't commit or save <repository>: some changed files use the repository's own git filter (<filter name>), and Nucleic doesn't run programs a repository's settings name, because agents can change them. Ask the agent of one of this project's chats to commit those files. If you wrote that filter yourself, define it in your global git config, and Nucleic runs it." | 6h |
| M13 | a verb that writes the work tree refused in a partial clone | "Nucleic didn't <action> in <repository>: it is a partial clone, and the files it would need are fetched from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs this repository's own network settings). Ask the agent of one of this project's chats to do it, or add a full clone (made without `--filter`) as the project instead." (the refusal's form says "change files" and "Ask the agent … to do it, or add a full clone…") | 6h |
| M14 | `stash push` refused in a repository whose index holds a submodule | "Nucleic didn't merge into <repository>: the project folder has uncommitted changes, and setting them aside in a repository with a submodule would run git inside the submodule with settings agents can change. Ask the agent of one of this project's chats to commit those changes or set them aside, then try again." (the refusal's form: "…it would first have to set aside the project folder's uncommitted changes, and doing that…") | 6h |
| M14b | a merge refused in a repository with submodules (`mergeGitlink`) | "Nucleic didn't merge in <repository> because it has submodules. A merge would run each submodule's own git settings on this Mac, and agents can change those. Updating by fast-forward still works. To merge, ask the agent of one of this project's chats to do the merge." (the refusal adds "or because Nucleic couldn't check whether it has any") | 6h |
| M15 | reftable refs inside a root | "Nucleic doesn't run git in <repository> yet: it stores its refs in the reftable format, which this version of Nucleic doesn't support in a repository agents can change." + "To use it with Nucleic now, ask the agent of one of this project's chats to run this in its sandbox: `git refs migrate --ref-format=files` (it needs git 2.46 or newer there)." + M67 + " Support for reftable will return in a later version." | 6h |
| M16'' | an autostash is present (`autostashPresent`) | "Nucleic didn't <merge, commit, rebase or run git> in <repository>: git set changes aside there (an autostash) and would bring them back by itself, which Nucleic doesn't allow in a repository agents can change." + "To end what is in progress without bringing them back, ask the agent of one of this project's chats, working in <the folder “<name>”, or "the repository's folder">, to run this in its sandbox: `git merge --quit`, or, if a rebase is in progress there, to run this in its sandbox: `git rebase --quit`. The changes then stay in the repository's stash list, where the agent can show them or bring them back." + M67 + " Then try again." | 6k |
| M16b | recovery after a crash found an autostash of a merge | "Nucleic didn't abort the interrupted merge in <repository> (the folder “<name>”) by itself: git set changes aside there (an autostash), and aborting would bring them back in a repository agents can change." + "To end the merge without bringing them back, ask the agent of the chat that works there, in that folder, to run this in its sandbox: `git merge --quit`. The changes then stay in the repository's stash list, where the agent can show them or bring them back." + M67 + " Nucleic checks again on the next launch." | 6i |
| M16b-rebase' | the same for a stopped rebase (the list item that offers End Rebase) | "Nucleic didn't abort the interrupted rebase in <repository> (the folder “<name>”) by itself: git set changes aside there (an autostash), and aborting would bring them back in a repository agents can change. Choose End Rebase on its item in the list of interrupted git operations (the item appears there after Nucleic's next start if it isn't there yet): Nucleic then ends the rebase without bringing the changes back (they stay in the repository's stash list) and puts the folder back on its branch without changing any file. The files stay as the stopped rebase left them: the chat's agent can resolve or undo them, and the chat can't ship until it has." | 6i |
| M17 | a commit refused: an operation is unfinished in the chat's worktree | "Nucleic didn't commit this chat's work in <repository>: a <merge, rebase, …> is unfinished in the chat's worktree (the folder “<name>”). The chat's changes are still in its worktree, uncommitted; nothing was lost. Ask the agent to finish or abort the <operation>, then <send the chat its next message; Nucleic commits at the end of that turn, ship again, promote again, or try again>." | 6g |
| M17b | the worktree is not on the branch Nucleic expects | "Nucleic didn't commit in <repository>: the worktree it was about to commit in (the folder “<name>”) is not on the branch Nucleic expects for it<: state>. Nothing was committed and no branch moved; changes in that worktree are still there, uncommitted. If an agent switched it, ask the agent to switch back to the expected branch, then <next step>." | 6g |
| M17c' | HEAD or the branch found wrong after a porcelain call | cause (HEAD changed): "Nucleic's git call in <repository> finished, but the worktree it ran in (the folder “<name>”) was not on the branch Nucleic expected when it did<: state>: its HEAD was changed while git ran, so git may have changed another branch."; (branch moved): "…finished, but the branch it worked on in the worktree (…) doesn't hold what Nucleic expected<: state>: the branch was moved while git ran, so Nucleic can't confirm what git changed." + " Nucleic didn't undo anything, because undoing could discard work." + (journaled: " This ship stays in the list of interrupted git operations until you acknowledge it." or " This promotion stays …") + " Ask the agent of one of this project's chats to show you that repository's branches, then <next step>." | 6i |
| M20 | the user's global config is reached through a link into an agent folder | "Nucleic doesn't read your global git config: it is reached through a link into <project>, a folder agents can change. Until your global git config is a file outside every folder agents work in, Nucleic's git runs without your name, email and other global settings, so its commits may carry no name or the wrong one. Agents could have changed that file while it was there: check its content before you use it again." | 6h |
| M21 | the checked-out branch is a symbolic ref | "Nucleic didn't run git in <repository>: the checked-out branch is an alias of another branch (a symbolic ref, for example `master` pointing at `main`), which Nucleic doesn't follow in a repository agents can change." + "Ask the agent of one of this project's chats to run this in its sandbox: `git symbolic-ref HEAD refs/heads/`, followed by the name of the branch the alias names; that changes no file." + M67 + " Then try again." | 6h |
| M22 | `.git` is a file pointing at a separate git directory | "Nucleic doesn't run git in <repository>: its `.git` is a file that points at a git folder somewhere else (a separate git directory, or a submodule of another repository). In a project agents can change, Nucleic only runs git where `.git` is the project's own folder, and agents can rewrite that file to point at any folder. If you set the project up this way yourself, add the repository that owns that git folder as the project instead. If you didn't, don't move or add the folder the file names: it may not belong to this project; ask the agent of one of this project's chats to put the project's own git folder back." | 6h |
| M23 | shared object store (alternates) | "Nucleic stopped running git in <repository>: it borrows its objects from another repository (a shared object store, for example after a clone with `--shared` or `--reference`), which Nucleic doesn't accept in a repository agents can change." + "If you made it that way yourself, add a fresh clone made without those options as the project instead. Or ask the agent of one of this project's chats to run this in its sandbox: `git repack -a -d`, and then, only if that succeeded, to delete the `alternates` file in the `info` folder of the `objects` folder inside `.git`; this works only when the other repository lies inside the project." + M67 + " Then try again." | 6i |
| M24 | too many loose refs and reflog files | "Nucleic didn't run git in <repository>: it has more loose refs and reflog files than Nucleic checks before updating refs (<n> in all)." + "Ask the agent of one of this project's chats to run this in its sandbox: `git pack-refs --all`. If that is not enough, ask it also to expire old reflog entries, which shortens how far back the reflog can undo changes." + M67 + " Then try again." | 6h |
| M25 | too many pack files | "Nucleic didn't run git in <repository>: its pack folder holds more files than Nucleic checks (<n>)." + "Ask the agent of one of this project's chats to run this in its sandbox: `git repack -a -d`, which combines the packs." + M67 + " Then try again." | 6h |
| M26 | the repository lock was not obtained within the call's deadline (`repositoryBusy`; M11's reason) | reason: "another git call of Nucleic was working in this repository (in this copy of Nucleic or in another one, such as a release, canary or development build) and didn't finish while Nucleic waited for it"; banner closing: "Change counts, commits and new chats for this project wait until it has finished; try again then." | 6g |
| M28 | a `git:` remote | "Nucleic doesn't fetch from or push to <the remote “<name>” or "this remote">: its URL starts with `git:`, git's own protocol, which is unencrypted and unauthenticated. Use an https or ssh address for it in the project's Remotes settings." | 6h |
| M29 | a refused folder link (`linkedFolder`, by step) | `worktree`, `chatStart`, `removal`, `restore`, `trunk`, `promotion`: five of them end "Remove the link (in Finder, move the link itself to the Trash (Finder moves a link, not the folder it points to); in Finder, press Shift-Command-Period to see hidden items such as `.git`), …" (restore and trunk: "Move that link to the Trash (…), then open the chat again: Nucleic makes the folder itself" / "then try again: Nucleic makes a new `.nucleic` folder itself"); the removal text adds "Don't move the folder the link points to into the project: an agent may have chosen it."; `promotion`: "Replace the link with a real folder, then promote again." | 6i |
| M32 | an interrupted index update recovered | "Nucleic finished an interrupted update of the git index of <repository>." / "Nucleic undid an interrupted update of the git index of <repository>, so the index is as it was before that update; check the changes Nucleic lists there before you commit." / "Nucleic repaired an interrupted update of the git index of <repository>; check the changes Nucleic lists there before you commit." | 6g |
| M34 | the Git LFS store holds too many entries | "Nucleic didn't run git in <repository>: its Git LFS store (the `lfs` folder inside `.git`) holds more files and folders than Nucleic checks (<n>) before it lets git start Git LFS in a repository agents can change." + "Ask the agent of one of this project's chats to run this in its sandbox: `git lfs prune`, which deletes the local copies of Git LFS files that are already pushed and no longer checked out (it needs Git LFS in the sandbox)." + M67 + " Then try again." | 6h |
| refusal `shallowWriteInProfile` | a call whose flag rewrites a shallow clone's record | "Nucleic didn't run git with `<flag>`: that option rewrites the repository's record of a shallow clone, which Nucleic can't do safely through its private copy of the git settings. Ask the agent of one of this project's chats to do it." (`<flag>` shown only in the checked form of 3.10; else "that option") | 6h |
| refusal `verbRefusedInProfile` | a command the profile cannot run faithfully | "Nucleic didn't run git's `<argument>`: Nucleic runs git with a private copy of the repository's settings, and this command can't run faithfully that way. Ask the agent of one of this project's chats to do it." (else "this command") | 6h |

**Redaction (H3-D18).** Values are never shown or logged. Key names are shown, except that the subsection of `credential.*`,
`url.*`, `http.*`, `lfs.*`, `remote.*`, `includeif.*` and any subsection containing `://`, `@` or `/` is replaced by `…` (for
example `credential.….helper`). At most five key names, then "and N more".

### 3.11 Git LFS

- **Which git-lfs.** `HostGitLFS.executable()` searches the app's augmented search path (`LoginShellPATH.augment`, so a Finder
  launch finds Homebrew's `/opt/homebrew/bin/git-lfs`), filtered like 3.4 (absolute entries outside every agent-writable root),
  and requires the `realpath` of the result to lie outside those roots too. Cached per file identity like git. The app never runs
  `git lfs …` (chain 15).
- **The push step (H3-D9).** Hooks are off, so LFS's `pre-push` hook no longer uploads objects. In the app runner, for verb `push`
  when the location uses LFS (the snapshot or the repository's own config defines `filter.lfs`, and `<C>/lfs` is a directory or the
  top-level `.gitattributes` contains `filter=lfs`), the runner first spawns `<abs git-lfs> push <remote> <sources>` with the
  hardened environment of 3.6.4 and the pins of 3.6.1 passed as `GIT_CONFIG_PARAMETERS` (the variable git itself uses for `-c`, so
  git-lfs's own git calls see them). Sources are parsed from the app's own push forms (`<branch>`, `HEAD:refs/heads/<b>`,
  `<sha>:refs/heads/<b>`). One place covers the four push sites (`WorktreeManager.swift:1206`, `1285`; `AppStore.swift:4282`,
  `33932`). With part R5 (landing 1) the step runs against the app-owned common directory (last bullet).
- **git-lfs missing.** Decided by the search above, without spawning git: the push is refused with M6 and LOG9.
- **Today, on a Finder launch** (second critic, S4; C). The app runner's environment is the app's own
  (`GitRunner.swift:270`, `ProcessInfo.processInfo.environment`), so its `PATH` is launchd's, without `/opt/homebrew/bin`.
  `git lfs install` writes a global `filter.lfs.clean = git-lfs clean -- %f` (and smudge and process forms) with
  `filter.lfs.required = true`, so in an LFS repository git cannot start `git-lfs`: `worktree add` (a new chat) and the app's `add`
  fail, and the `pre-push` hook fails the push. Landing 1 fixes that as a side effect: row d3 replaces the leading bare `git-lfs`
  in the user's values with the absolute path found here, so a Finder-launched app gets the real content in a new chat's worktree
  and real objects on a push (drill O10 expects both, and records that the same steps fail before landing 1).
- **Repository config read by git-lfs.** git-lfs reads repository config itself: `lfs.extension.<name>.*` runs when git uses
  git-lfs as a filter (chain 20), and `lfs.standalonetransferagent` or `lfs.customtransfer.<name>.path` run when git-lfs pushes
  (chain 21). Both names are the agent's choice, so no pin covers them. Part R5, in landing 1, runs the push step against the
  app-owned common directory `S` of 3.12 (`GIT_COMMON_DIR=<S>`), so git-lfs never reads repository config there: chain 21 closes
  race-free. `S/config` carries the remotes' URL keys as data (3.12.2), and `S/lfs` links to `<C>/lfs`, where git-lfs keeps the
  objects it pushes (H3-D51; git-lfs's documentation for `lfs.storage`, D; drill O10 with R5 confirms). Chain 20 closes for every
  call with the profile: git-lfs, started by git as the filter, reads `S/config` too, so `lfs.extension.*` in `<C>/config` is never
  read (this revision; drill O10 extended).
- **LFS endpoints** (third review, the first critic's S7). `url.*.insteadof`, `remote.<r>.lfsurl`, `remote.<r>.lfspushurl`,
  `lfs.url` and `lfs.pushurl` are carried as data, and git-lfs reads `.lfsconfig` from the tree; git-lfs applies them itself and
  does not honour `GIT_ALLOW_PROTOCOL`, and a `file://` endpoint makes it write objects into a local folder (not probed: it needs an
  LFS server). So before the push step, part R5 computes the endpoints from the carried keys and the tree's `.lfsconfig` (read with
  `SessionFileOpen.readRegularFile`, 64 KiB, as git config text), applying the carried `insteadOf` rewrites, and runs the step only
  when every endpoint's scheme is `https`, `ssh` (or the scp-like `host:path` form) or `http`; otherwise it does not push, posts M6's
  variant "…its Git LFS server is not one Nucleic contacts (a folder on this Mac)" and logs LOG9 `reason=endpoint`. `http` is kept,
  which the critic did not list, because owner answer e6 keeps plain `http` for git remotes and a plain-`http` LFS server reaches no
  local folder (H3-D77).

### 3.12 The app-owned profile: every call that can run a program, against a git directory the app owns

Built in landing 1. Option R (owner answers 0 and b, 2026-11-16) built it for the turn-end reads; this revision (step 0's items 1
and 2; question h, recommended answer) uses it for **every** call in the profiled class of 3.3: the former reads, the automatic
writes (the nvrsion per-edit commit, snapshots, lock reconcile, autoship), new chats, explicit ship and push, and the SDK's calls.
What section 5.8 called stage W2 is therefore built in landing 1. The name "option R" is kept for the parts (R1, R2, R4, R5, R6,
R8); the read scopes of part R3 are dropped, because no call needs to be inside a scope to get the profile.

#### 3.12.1 What it covers

Every profiled call in both runners, so on every git version git reads no repository config, no system or global config file, no
hooks directory and no `info/attributes`: hooks (traditional and configured, step 0's decoy included), `core.fsmonitor`, filters,
merge drivers, `diff.<d>.*`, `lfs.extension.*`, `lfs.customtransfer.*`, URL-scoped `http.*` keys and every other program key in
repository config are never read, so there is nothing to pin, check or race. It closes chains 2, 3 (filters, configured hooks), 4,
5, 6 (filters, merge drivers, configured hooks), 12, 14, 20, 21, 24, 25, R1 (clean filters) and R2 (configured hooks, filters)
without a race (section 2). It does not touch what git reads from the work tree, from the admin directory or through the
`commondir` file (3.12.8). With the third review's rules (step 5a of 3.5.1 and the descriptor writes of 3.12.4) it also closes
chains 26 to 30, which are not program runs through config but writes into, or through, agent-writable places.

#### 3.12.2 The app-owned common directory

**One `S` per git directory (step 0b; H3-D87).** As first written there was one `S` per common directory, and `S/config` carried the
keys of `<T>/config.worktree` too. But `config.worktree` belongs to one worktree, and step 0b showed what one shared `S` does (V,
2.39.5 and 2.56.1): in a repository with `extensions.worktreeConfig`, a linked worktree made sparse (`sparse-checkout set a`, which
writes `core.sparseCheckout` and `core.sparseCheckoutCone` into that worktree's `config.worktree` only) and the main checkout full,
`merge other` in the sparse worktree through an `S` built for the main checkout **wrote `b/1` and `b/new` outside the cone and
cleared their skip-worktree bits**, where plain git wrote nothing outside `a/`; identity keys in one worktree's `config.worktree`
reached the other's commits the same way; and two worktrees would have rewritten one `S/config` with each other's keys at each
stamp change. So the app keeps one `S` per **git directory**: for each recorded common directory `C` a per-repository folder
`P = <NucleicPaths.dataRoot>/host-git/<first 16 hex digits of SHA-256 of C>` (mode 0700), and in it
- `S = P/main` for the main checkout (`GIT_DIR = C`) and for a bare location (3.5.1 step 7);
- `S = P/wt-<first 16 hex digits of SHA-256 of the admin directory's name>` for the linked worktree whose admin directory is
  `<C>/worktrees/<name>`. The name is hashed, so no byte an agent chose (an admin directory can be named `main`, or anything a file
  name can hold) becomes part of an app path, and `main` cannot collide with a worktree. `<name>` is always the name as the
  `<C>/worktrees` listing gives it, never the spelling of a `.git` pointer (H3-D98). The path arithmetic is one pure function,
  `HostGitProfile.profileDirectory(commonDirectory:adminDirectoryName:dataRoot:)`, which takes a listed name; a caller that has only a
  location gets the listed name from `HostGitProfile.listedAdminDirectoryName(location:identity:)`, which lists `<C>/worktrees`
  through a descriptor and takes the entry whose identity equals `HostGitLocationIdentity.admin` (4.1; dispatch check, H3-D104).
Every `S` of one `C` links to the same children of `C` (the table below); they differ only in `config` (and its included file) and in
the stamps that decide a refresh. Each `S` is built into a temporary sibling `P/.build-<UUID>` and renamed into place, by one actor
per common directory, so that two calls never build or refresh an `S` of the same repository at once. The data root is outside every container mount (H2's mount guard will refuse any mount covering it); until H2,
the builder checks that `S` is not inside an agent-writable root, and if it is, the call is refused with M11 and LOG13 `fallback`.
There is no fallback to the plain location (H3-D56): as first written, option R fell back to the normal profile, which after step
0 means a configured `post-index-change` hook at every turn end. A shared `<dataRoot>/host-git/global` (the user's carried keys
only, no repository) serves the no-location calls of 3.3.

**Building, refreshing, and two builders** (third review: the second critic's should-change on rebuilding, the first critic's S5).
Step 5a of 3.5.1 runs before every build and refresh, so no link of `S` is made to a child of `C` that is itself a link. The
directory and its links are built **once**, into a temporary sibling that is renamed into place. When that rename meets an existing
`S` (`EEXIST` or `ENOTEMPTY`), another builder won, in this process or another (two app instances, or the app and a test): the
loser removes its sibling, re-validates the existing `S` (every entry of the table below by `lstat`, links naming exactly the
expected targets) and uses it; a failed validation is M11 with reason `build-failed`. A **refresh**, when a stamp changed, rewrites
only `S/config`, `S/global` and the copies, each by git's lock protocol: create `<name>.lock` with `O_CREAT | O_EXCL`, write and
`fsync` it, rename it onto `<name>`; a held lock (git itself writing `S/config` for a running `push -u`) makes the refresh wait on
the per-`C` actor below, never replace the file under git. The directory is never replaced while a call may be using it. **Config
writes and replays are serial per repository**: a profiled call whose verb is on S0-10's list of config-writing calls (`push -u`,
`branch --track`, `remote add|set-url|rename|remove`, `worktree add -b` with a tracking start point, and from step 0b `branch -d|-D`,
which deletes the `branch.<b>` section, and a `checkout` or `switch` whose arguments are one name and no path, which git's guess
can turn into a new branch with upstream config when only `origin/<name>` exists) holds the per-`C` actor from its
before-listing of `S/config` until its replay is installed; a refresh of **any** `S` of that `C` waits for it (they all carry
`<C>/config`'s keys), and other calls (reads included) do not wait. So no refresh can lose an upstream written by a running push before the after-listing, and no stale `S/config` can be
taken as fresh. Test `refreshNeverReplacesConfigUnderARunningWrite`, `twoProcessesBuildingOneProfileShareIt` (R1).

**When each `S` is created, refreshed and removed** (step 0b; H3-D87). The replay journal and the per-`C` actor stay per `C`.
- **Created** on the first profiled call whose location has that git directory, under the per-`C` actor; nothing is built ahead.
  `worktree add` makes a new admin directory, and the new worktree's `S` is built on its first call. `worktree add` itself runs in the
  calling git directory's `S`; its children (`reset --hard`, and on 2.56 `symbolic-ref` for `--orphan`) get `GIT_DIR=<S>/worktrees/<id>`
  and inherit `GIT_COMMON_DIR` (step 0b, S at both tags), so they read the calling worktree's carried keys. Plain git's children read
  the new admin directory's `config.worktree`, which git copied from the calling worktree's (when `extensions.worktreeConfig` is set)
  without `core.bare = true` and `core.worktree`, neither of which `S` carries from a repository: the same keys. The fix-up then makes
  that copy into the real admin directory (3.12.4).
- **Refreshed** when one of its stamps changed: those of `<C>/config`, `<C>/info/exclude` and the copied excludes and attributes
  files, which every `S` of `C` shares, and its own: the identity (device and inode) of its admin directory `T` and the stamp of
  `<T>/config.worktree` (for `P/main`, of `<C>/config.worktree`). An admin directory removed and re-created under the same name has a
  new identity, so its `S` is rebuilt rather than reused.
- **Removed** with its admin directory: by `HostGitWorktreeAdmin.prune` and `removeAdminDirectory` after they remove `<C>/worktrees/<n>`
  (3.12.4; each removes the `S` of the name as listed, `removeAdminDirectory` after matching the entry it opened by identity), by the
  runner after a successful `worktree remove --force <path>` (before the spawn the runner resolves `<path>`'s location with
  `HostGitLocationResolver.checkWorkTree`, takes its identity and the listed name with `listedAdminDirectoryName`, and keeps that name
  in `HostGitAfterCall.removedAdminDirectoryName`; after the removal the admin directory is gone, so nothing is read then; H3-D104),
  and by the SDK's copies under its own root (3.12.7). Admin directories the agent or the user's
  own git removes are found by a **sweep**: whenever any `S` of `C` is built or refreshed, under the per-`C` actor, the builder lists
  `<C>/worktrees` through a descriptor (step 5a has checked it) and removes every `P/wt-<h>` whose `h` matches no admin directory's
  name there, recursively with `unlinkat` relative to a descriptor of `P` (it holds only app-written files and links, and a link is
  removed as an entry, never followed). A call already running in a swept `S` has had its admin directory removed under it; it fails as
  git fails when its `GIT_DIR` vanishes, which is data and never a program run. Decided (10.24 and 10.25; H3-D98 and H3-D99): the
  admin directory's name that is hashed is the one in the `<C>/worktrees` listing, matched by identity (H3-D98), and a whole `P`
  whose `C` is no longer recorded (after a safe-move or a project removal) is removed by a sweep at launch (H3-D99):
  `HostGitReadRepository.sweepUnrecordedRepositories`, called once by `HostGitLaunchRecovery.run`, which part J calls from
  `recoverInterruptedGitOperations` (4.1; H3-D106). It considers only entries of `<dataRoot>/host-git` whose name is 16 hex digits
  (so `global`, `journal`, `replay`, `index` and `sdk` are never touched), takes the repository lock of that hash, re-reads
  `HostGitTrust.current` inside it, and removes the folder only when the hash is still no recorded common directory's. It never
  touches `<dataRoot>/host-git/sdk` or anything below it (H3-D117): the app does not know which SDK profile folders are in use, and the
  two sides are not known to derive a repository's hash from the same canonical path; the SDK's folders of repositories no longer
  used stay on disk (10.28).
- **The per-`C` actor** of this section is declared as `HostGitRepositoryLock` (4.1, R1's file; H3-D105): an async lock per
  repository hash, not reentrant, held by every build and refresh (R1), by a config-writing call from its before-listing to its
  installed replay (R2), by the completion of a pending replay (R2 before the next profiled call, J's launch call through R6), and by
  the launch sweep. R2 takes it after `readLocation` has returned, never around it, so the build inside never waits on itself.
- **`worktree move`** keeps the admin directory's name (step 0b, V on 2.39.5, 2.47.3 and 2.56.1: the moved worktree's `.git` still
  names `<C>/worktrees/<n>` and the admin directory's `gitdir` names the new path), so its `S` is unchanged; the app runs no
  `worktree move` (C). `worktree repair` is refused in the profile and R7's repair renames nothing (3.12.4).
- **Quarantine** stays per repository (3.10): every `S` of a quarantined `C` is refused alike, and none is removed by it.

`S` holds:

| Entry | What | Why |
|---|---|---|
| `config` | written by the app: `core.repositoryformatversion`, `core.bare` (`true` when the location has no work tree, a bare location; `false` otherwise; step 0b, H3-D95), the carried keys of `<C>/config` (below), and for an exempt location the e7 keys (3.6.6), escaped and read back (below); then, when `<C>/config` sets `extensions.worktreeConfig` to true (git reads `config.worktree` only then, D) and this git directory's `config.worktree` has carried keys, one last section `[include] path = config.worktree-carried`. Never `extensions.worktreeConfig`, never an include carried from a repository. The required markers are no longer here (third review: row g of 3.6.1) | the only repository config git reads. With `core.bare = false` a bare location ran as a non-bare repository: `rev-parse --is-bare-repository` said `false`, `status` listed `HEAD`, `config` and `description` as untracked and the tree as staged deletions, and `fetch <src> main:main` was refused as a fetch into the checked-out branch (step 0b, V on 2.39.5 and 2.56.1) |
| `config.worktree-carried` | written by the app when the row above includes it: the carried keys of this git directory's own `config.worktree` (`<T>/config.worktree`, or `<C>/config.worktree` for `P/main`), through the same carried list, escaping and read-back | git reads an included file at the include's place, so these entries come after `<C>/config`'s, which is the order in which git reads the local and the worktree file, and later wins. A separate file, not entries in `S/config`, because git's config writer (`push -u`, `branch --track`) edits `S/config` only, and the replay's listings (`git config --file S/config --null --list`, which follows no include) then see exactly what plain git's writer would change in `<C>/config` |
| `global` | written by the app: the user's system and global values of the carried keys (system first, then global, so the later wins as in git), and of the keys carried from the user's files only (below); the user's `core.excludesFile` and `core.attributesFile` when they lie outside every agent-writable root; the user's own driver definitions (`filter.<d>.*`, `merge.<d>.driver`, `.name`, `.recursive`) from system and global files outside every agent-writable root (H3-D62); for an exempt location the e7 keys | passed as `GIT_CONFIG_GLOBAL`, with `GIT_CONFIG_NOSYSTEM=1` (both honoured by 2.39, V). Per repository, because the user's `includeIf "gitdir:…"` sections are evaluated for it; every `S` of one `C` gets the same text, derived once per common directory (3.6.5) |
| `objects` | a link to `<C>/objects` | objects read and written land in the real store (V, this revision: byte-identical to plain git) |
| `shallow` | a link to `<C>/shallow` (dangling when the repository is not shallow) | as first written. A call that would rewrite it (`--depth`, `--deepen`, `--shallow-since`, `--shallow-exclude`, `--unshallow`, `--update-shallow`) is refused in the profile, because git writes a lock beside the target and renames it over the link (S, `lockfile.c`; not probed); the app passes none of them |
| `refs`, `packed-refs`, `reftable` | links to the same names in `C` (dangling when absent) | git requires a common directory to look like one; refs themselves are found through the admin directory's `commondir` file (finding 19), so ref writes land in `C` (V: refs and reflogs written by commit, merge, rebase, update-ref, branch, push and `remote` were identical to plain git's; with `extensions.refStorage=reftable` on 2.47.3 and 2.56.1 the refs and reflogs were identical and only the tables' random file names differed) |
| `worktrees` | a link to `<C>/worktrees`, which step 5a has checked is a real directory | `worktree add`, `remove` and `lock` write admin directories here (`prune` and `repair` are refused in the profile, 3.12.4), and git checks through it whether a branch is checked out in another worktree (V: `worktree add` through the profile made an admin directory byte-identical to plain git's) |
| `rr-cache` | a link to `<C>/rr-cache` (dangling when absent) | rerere's recorded resolutions (V: with `rerere.enabled` git created `<C>/rr-cache` through the dangling link) |
| `lfs` | a link to `<C>/lfs` (dangling when absent) | git-lfs keeps its objects under the common directory (H3-D51) |
| `info/exclude` | a copy of `<C>/info/exclude`, read with `SessionFileOpen.readRegularFile` (64 KiB), refreshed when its stamp changes | untracked listing identical to today; a copy, so a FIFO swapped in cannot block git |
| `info/excludes-repository`, `info/attributes-repository` | copies (64 KiB each, read with `SessionFileOpen.readRegularFile`) of the files that the repository's own `core.excludesFile` and `core.attributesFile` name; `S/config` then names the copies. Third review (the first critic's M5, chain 29): copied when the named file lies inside the work tree or `C`, **or** outside the repository and outside every agent-writable root (it is the user's, like the global one). A named file inside an agent-writable root but outside the repository, or one that cannot be read as a regular file of at most 64 KiB, makes the staging verbs (`add`, `commit`, `stash`, `checkout`, `merge`, and the rest of row g's list) unavailable in that repository (`HostGitProfileFailure.excludesOutsideRepository`, message M11b); reads keep running with the copy absent | an honest repository's own ignore and attribute files keep working. Without the file, `add -A` stages files the user ignores, which autoship then pushes (V on 2.54.1 with this layout: a file ignored only through the repository's `core.excludesFile` was committed). Reading a file outside the agent-writable roots puts its bytes only into `S`, which no container mounts, and uses them as patterns |
| `HEAD` | **a link to `<C>/HEAD`** (third review: both critics' first item; the revision had an app-written placeholder) | git reads the main worktree's `HEAD` from the common directory. With a placeholder naming another ref, a call from a linked worktree checked out and deleted the branch the main checkout had checked out, which plain git refuses (V, 2.39.5 and 2.56.1). With the link, the branch guards of `checkout`, `branch -D\|-f`, `rebase`, `reset`, `merge`, `symbolic-ref`, `update-ref` and `worktree add\|remove` matched plain git from both kinds of worktree (V, the first critic on 2.39.5 and 2.56.1, 15 operations; re-run in this pass on 2.47.3 for `checkout`, `branch -f\|-D`, `rebase` and `worktree list`); only the path in git's messages names `S`. With reftable (`<C>/HEAD` the stub `ref: refs/heads/.invalid`) the guards held too: from the linked worktree `checkout main` and `branch -D main` were refused, from the main checkout `checkout wt` was refused, and a commit in the linked worktree moved only its branch (step 0b, V on 2.47.3 and 2.56.1). Step 0b also read the source (`refs.c`, `branch.c`, `builtin/branch.c` at both tags): the only caller that writes the main worktree's `HEAD` through another worktree's ref store is `replace_each_worktree_head_symref`, called only by a branch rename (`branch -m\|-M`, not `-c\|-C`), so no other app verb rewrites it. Step 0b also noted that a reflog walk of the main worktree from another worktree (`reflog expire --all`, `rev-list --reflog`) would read and write `S/logs/HEAD`, which does not exist (`S` has no `logs` link); the app runs neither (C). One verb diverges: `branch -m` of the main checkout's branch, run from a linked worktree, makes git rewrite the main worktree's `HEAD` by lock and rename, which replaces the link with a file and leaves `<C>/HEAD` naming the old branch (V, this pass, 2.47.3). The app never runs `branch -m`, so the profile refuses `branch -m\|-M\|--move` (3.12.4) |
| no `hooks`, no `info/attributes`, no `config.worktree`, no `modules`, `remotes` or `branches` | | |

**How a key is matched against the lists** (step 0b; H3-D91). As first written, "`*` stands for one subsection" left the patterns
ambiguous: under it `hook.*`, `gpg.*`, `filter.*`, `alias.*`, `trailer.*`, `include.*`, `includeif.*`, `receive.*` and the two `lfs`
patterns matched only two-part keys, so `hook.<n>.command`, `filter.<d>.clean`, `gpg.ssh.program`, `alias.<n>.command` (2.54 and
later), `trailer.<t>.cmd`, `includeif.<cond>.path` and `receive.fsck.<id>` were in neither list, and `credential.*helper` matched
nothing git documents (step 0b, S0-14). The matcher, `HostGitProfileKeys.matches(_:key:)`, is exactly this:
- **A key** is what `git config --null --list` prints: `section[.subsection].name`. The section is the text before the first dot
  and the name the text after the last dot; anything between is the subsection, which may itself contain dots (as in
  `url.https://h.example/.insteadof`) and may be empty (`[s ""]` gives `s..n`). git prints the section and the name lowercased
  (they are case-insensitive in git) and the subsection as written (case-sensitive in git; the legacy `[section.Sub]` form is
  lowercased by git's parser, so it arrives lowercased: D, git-config(1); step 0b did not probe the legacy form, and R6's
  `matcherFollowsGitCaseRules` runs real git's listing on it).
- **A pattern** has one of five forms. `s.n` matches a key of section `s` with no subsection and name `n`; `s.*` (two parts) matches
  every key of section `s` that has no subsection. `s.X.n` matches section `s`, subsection `X` and name `n`, where `X` is either `*`
  (any subsection, empty and dotted ones included) or a literal, and `n` is either a literal or `*` (any name). `s.**` matches every
  key of section `s`, with or without a subsection. `s.X.**` (with `X` a literal) matches every key of section `s` whose subsection is
  `X` or begins with `X.` (so `lfs.extension.**` matches `lfs.extension.<name>.clean`, whose subsection is `extension.<name>`).
- **Case.** Sections and names compare after ASCII lowercasing, as git compares them. A literal subsection compares byte for byte in
  `carried` (git's own rule, so a carried pattern never matches more than git would read under it) and ASCII case-insensitively in
  `neverCarried` (wider, which is the safe side: git-lfs, for one, compares its subsections case-insensitively, N1).
- **Precedence.** A key matched by any `neverCarried` pattern is never carried, whatever else matches it; a key is carried only when
  a `carried` pattern matches it and no `neverCarried` pattern does; a key that neither list matches is **not carried** (it is
  dropped and LOG13 counts it), and `irrelevant` only records why such a documented key may stay dropped.

**The carried keys** (`HostGitProfileKeys.carried`, one frozen constant, in the notation above; from `<C>/config` into `S/config`,
from this git directory's own `config.worktree` into `S/config.worktree-carried` (above), and from the user's system and global
files into `S/global`):
- *Repository format*: `core.repositoryformatversion`, `extensions.objectformat`, `extensions.compatobjectformat`,
  `extensions.refstorage`, `extensions.partialclone`, `extensions.preciousobjects`, and from the third review (both critics' item on
  relative worktrees) `extensions.relativeworktrees` and `extensions.noop`. Any other `extensions.*` key in the repository makes the
  profile unavailable for it (M11): git would refuse the repository with it and misread it without it. At v2.56.0 that is
  `extensions.submodulePathConfig` (it makes `submodule.<name>.gitdir` paths authoritative) and any extension newer than the ceiling,
  `extensions.objectStorage` on `master` among them (chain 30). `extensions.relativeWorktrees`, which git sets itself when a worktree
  is added or repaired with `worktree.useRelativePaths=true` or `--relative-paths` (git 2.48 and later), is carried: it names no
  program or file, and a commit through the profile in such a repository matched plain git with and without it (V, 2.56.1). Without
  it every app git call in such a repository would have been refused, silently, for honest users of that setting.
- *Content conversion*: `core.autocrlf`, `core.eol`, `core.safecrlf`, `core.checkroundtripencoding`, `core.filemode`,
  `core.symlinks`, `core.ignorecase`, `core.precomposeunicode`, `core.protecthfs`, `core.protectntfs`, `core.longpaths`,
  `core.bigfilethreshold`, `core.quotepath`, `core.whitespace`, `core.commentchar`, `core.commentstring`, `i18n.commitencoding`,
  `i18n.logoutputencoding`.
- *Index and stat data*: `core.checkstat`, `core.trustctime`, `core.ignorestat`, `core.untrackedcache`, `core.splitindex`,
  `core.sparsecheckout`, `core.sparsecheckoutcone`, `index.version`, `index.skiphash`, `index.sparse`, `feature.manyfiles`,
  `sparse.expectfilesoutsideofpatterns`, `splitindex.maxpercentchange`, `splitindex.sharedindexexpire`.
- *Storage*: `core.compression`, `core.loosecompression`, `pack.compression`, `core.sharedrepository`, `core.createobject`,
  `core.fsync`, `core.fsyncmethod`, `core.logallrefupdates`, `core.filesreflocktimeout`, `core.packedrefstimeout`,
  `core.warnambiguousrefs`, `core.abbrev`. The two lock timeouts are **capped** at 5000 milliseconds when carried from the
  repository (third review, the first critic's S6): an agent value of hours would otherwise make every app ref update wait that long;
  the user's own values are carried as written.
- *Identity and messages*: `user.name`, `user.email`, `user.useconfigonly`, `author.name`, `author.email`, `committer.name`,
  `committer.email`, `commit.cleanup`, `init.defaultbranch` (global only).
- *Branches and remotes*: `branch.*.remote`, `branch.*.merge`, `branch.*.pushremote`, `branch.*.rebase`, `branch.autosetupmerge`,
  `branch.autosetuprebase`, `remote.*.url`, `remote.*.pushurl`, `remote.*.fetch`, `remote.*.push`, `remote.*.tagopt`,
  `remote.*.prune`, `remote.*.prunetags`, `remote.*.mirror`, `remote.*.promisor`, `remote.*.partialclonefilter`,
  `remote.*.skipdefaultupdate`, `remote.*.lfsurl`, `remote.*.lfspushurl`, `remote.pushdefault`, `url.*.insteadof`,
  `url.*.pushinsteadof`, `lfs.url`, `lfs.pushurl`, `push.default`, `push.autosetupremote`, `push.followtags`, `pull.rebase`,
  `pull.ff`, `fetch.prune`, `fetch.prunetags`, `fetch.writecommitgraph`, `checkout.defaultremote`, `checkout.guess`,
  `credential.username`, `credential.*.username`, `credential.usehttppath`, `submodule.*.url`, `submodule.*.path`,
  `submodule.*.branch`, `submodule.*.active`.
- *Merging and output*: `merge.ff`, `merge.conflictstyle`, `merge.renames`, `merge.renamelimit`, `merge.directoryrenames`,
  `merge.log`, `merge.branchdesc`, `merge.defaulttoupstream`, `merge.suppressdest`, `merge.verbosity`, `rebase.autosquash`,
  `rebase.autostash`, `rebase.updaterefs`, `rebase.missingcommitscheck`, `rerere.enabled`, `rerere.autoupdate`, `diff.renames`,
  `diff.renamelimit`, `diff.algorithm`, `diff.noprefix`, `diff.mnemonicprefix`, `diff.relative`, `diff.context`,
  `diff.interhunkcontext`, `diff.indentheuristic`, `diff.suppressblankempty`, `status.renames`, `status.renamelimit`,
  `status.showuntrackedfiles`. **Carrying `merge.ff`, `merge.renames`, `merge.directoryrenames`, `merge.conflictstyle` and rerere is
  a supervisor decision** (H3-D79; the second critic's should-change on silent decisions): through them the agent can steer the shape
  and result of the app's merges, as plain git lets it today; not carrying them gives results unlike the user's own git (V, the first
  critic's G2.3). The agent already writes the content being merged, so steering the merge adds no reach; and the result stays the
  one the user's own git would produce. `branch.*.mergeoptions` is not carried (below).
- *Network data, from the user's system and global files only* (`HostGitProfileKeys.userFilesOnly`): `http.**` (proxy, CA file,
  extra headers, version, buffer and timeout keys, cookie file, with or without a URL subsection), `protocol.version`, and from step
  0b `transfer.fsckobjects`, `fetch.fsckobjects` and `fetch.fsck.*` (H3-D94; `fetch.fsck.skiplist` is a file and never carried). The
  repository's own `http.*` keys are not carried (chain 14).
- *Honest-result keys, from every source* (step 0b; H3-D92; the table below): `attr.tree`, `branch.*.description`,
  `core.usereplacerefs`, `transfer.credentialsinurl`, `submodule.active`, `add.ignoreerrors`, `merge.renormalize`,
  `core.hidedotfiles`; and from the user's global file into the no-location file only, beside `init.defaultbranch`:
  `init.defaultobjectformat`, `init.defaultrefformat`.

**Never carried, from any source** (`HostGitProfileKeys.neverCarried`, the test's list; an exempt location's e7 keys and the
user's own driver definitions above are the only exceptions): every key that names a program, a hook or a file git would execute
or write (`core.fsmonitor`, `core.hookspath`, `core.editor`, `core.pager`, `core.askpass`, `core.sshcommand`, `core.gitproxy`,
`core.alternaterefscommand`, `core.worktree`, `hook.**`, the repository's `filter.**` and `merge.*.driver`, `diff.external`,
`diff.*.textconv`, `diff.*.command`, `gpg.**`, `credential.helper`, `credential.*.helper`, `sequence.editor`, `trailer.**`,
`alias.**`, `uploadpack.**`, `receive.**`, `remote.*.uploadpack`, `remote.*.receivepack`, `remote.*.vcs`, `submodule.*.update`,
`submodule.*.ignore`, `lfs.extension.**`, `lfs.customtransfer.**`, `lfs.standalonetransferagent`, `pull.twohead`, `pull.octopus`
(strategy names, which can resolve to a `git-merge-<name>` program on `PATH`), `branch.*.mergeoptions` (third review, the first
critic's S3: its `-s <name>` resolves `git-merge-<name>` the same way, and its `-X ours|theirs` changes merge results),
`worktree.userelativepaths`), `include.**`, `includeif.**`, `extensions.worktreeconfig`, and the repository's `core.excludesfile`
and `core.attributesfile` (replaced by the copies above). **Completed by step 0b** (S0-14; documented keys that name a program, a
file or a transport and were in neither list; the profile already dropped them, so this completes the test's list and is not a
hole): programs `gc.recentobjectshook`, `interactive.difffilter`, `imap.tunnel`, `sendemail.smtpserver` (a sendmail path),
`sendemail.cccmd`, `sendemail.tocmd`, `sendemail.headercmd`, `pager.*`, `browser.*.cmd`, `browser.*.path`, `web.browser`,
`man.*.cmd`, `man.*.path`, `man.viewer`, `difftool.*.cmd`, `difftool.*.path`, `mergetool.*.cmd`, `mergetool.*.path`,
`guitool.*.cmd`, `instaweb.httpd`, `instaweb.modulepath`, `diff.tool`, `diff.guitool`, `merge.tool`, `merge.guitool`,
`ssh.variant`, `core.fsmonitorhookversion`, `uploadpack.packobjectshook` (inside `uploadpack.**`); files `commit.template`,
`mailmap.file`, `mailmap.blob`, `blame.ignorerevsfile`, `diff.orderfile`, `fsck.skiplist`, `fetch.fsck.skiplist`,
`receive.fsck.skiplist` (inside `receive.**`), `init.templatedir`, `sendemail.aliasesfile`, `sendemail.smtpsslcertpath`,
`fsmonitor.socketdir`; transport `remote.*.proxy`, `remote.*.proxyauthmethod` (H3-D93), `protocol.allow`, `protocol.*.allow`,
`fetch.bundleuri`, `transfer.bundleuri`, `promisor.acceptfromserver`, `promisor.acceptfromserverurl`, `bundle.**`; and the
signing switch `push.gpgsign` (H3-D93). (Step 0b's list also names `attr.tree` among the file keys; it names a tree in the
repository, not a file, and is carried, H3-D92.)

**The honest-result keys** (step 0b, S0-14 item 4; H3-D92, H3-D93, H3-D94). Documented data keys that were in neither list and whose
absence changes what the app commits or merges, decided by one rule: **carry a key if it is pure data that cannot name a program, a
file outside the repository, or a transport, and git reads it from the common directory's config in this layout; never carry it
otherwise; where the rule does not settle a key, take the safe side and record the choice as a supervisor decision.**

| Key | What it does | Carried | Why | What the user sees if not carried |
|---|---|---|---|---|
| `attr.tree` | git reads attributes (line endings, filter and diff assignments) from this tree instead of the work tree's `.gitattributes` (2.40 and later) | yes, every source | names a revision in the repository, no file, program or transport; read from local config; dropping it changes what is staged. It adds no reach: the agent already writes `.gitattributes`, and a filter it assigns still needs a definition, which only the user's files give (H3-D62) | — |
| `branch.*.description` | the branch's description, which `merge.branchdesc` (carried) puts into merge messages | yes, every source | data; carrying `merge.branchdesc` without it was inconsistent | — |
| `core.usereplacerefs` | whether `refs/replace/*` replaces objects | yes, every source | a boolean; a user's `false` was dropped, so app calls honoured replacement refs the agent can write while the user's own git does not | — |
| `transfer.credentialsinurl` | `allow`, `warn` or `die` when a remote URL holds a password | yes, every source | a keyword; dropping it loses a user's `die`. A repository value is read after the user's (local after global) and can relax a user's `warn` or `die` to `allow`, exactly as plain git lets it; the URL and any password in it are themselves the repository's (`remote.*.url` is carried), so relaxing the check reaches nothing new (check of step 0b's revision: the earlier "can only make app pushes stricter" was false) | — |
| `submodule.active` | pathspecs saying which submodules are active | yes, every source | data; `submodule.*.active` was carried and this form was not | — |
| `add.ignoreerrors` | `add` skips files it cannot read instead of failing | yes, every source | a boolean; with it dropped, an `add` the user's git completes in part fails in the app. It can only leave files out of a commit | — |
| `merge.renormalize` | a three-way merge renormalises the three stages through the attributes | yes, every source | a boolean; filters it applies are defined only by the user's files (H3-D62) or are undefined and refuse (row g) | — |
| `core.hidedotfiles` | on Windows, whether files git creates whose names start with a dot are hidden | yes, every source | a keyword; no effect elsewhere | — |
| `init.defaultobjectformat`, `init.defaultrefformat` | the object and ref format of a new repository | yes, from the user's global file into the no-location file | read only by `init` and `clone`, which run with no location (3.3), like `init.defaultbranch`; dropping them made new Control projects ignore the user's choice | — |
| `transfer.fsckobjects`, `fetch.fsckobjects`, `fetch.fsck.*` | check objects received by fetch, and the severity of each check | yes, **from the user's system and global files only** (H3-D94) | booleans and message ids that name nothing; dropped, the user's integrity check was silently skipped. The rule would carry them from every source; the repository's own values are left out because an agent could only use them to relax a check on objects from a server it chose | a repository-local fsck setting is not applied to app fetches |
| `remote.*.proxy`, `remote.*.proxyauthmethod` | a proxy for one remote | **no** (H3-D93) | a proxy URL names where the transport connects, which the rule never carries; a repository's would be the agent's choice, as `http.*` is (chain 14). The rule does not settle a value from the user's own global file, which is unusual for a per-remote key; the safe side is taken | a per-remote proxy set in the repository or in the user's global file is not used by app fetches and pushes; `http.proxy` from the user's files still is |
| `push.gpgsign` | sign pushes | **no** (H3-D93) | it names no program but makes git run the signing program over content the agent chose, the class of chain 18, whose switches H3 takes only from the user's files as pins; no pin row exists for it, and the rule does not settle a switch, so the safe side is taken | pushes from the app are not signed; a server that requires signed pushes refuses them |

Keys git reads only from particular files are **irrelevant**, with that reason: `safe.directory` and `safe.barerepository`
(protected configuration; `uploadpack.packobjectshook` is protected configuration too, and `uploadpack.**` already never carries it)
and `trace2.**` (system and global only). Dropping `safe.directory` from
`S/global` costs nothing: git checks ownership only during discovery, and every located call sets `GIT_DIR` (S, `setup.c`; V on
2.39.5 and 2.56.1: a repository owned by another user gave "detected dubious ownership" under discovery and ran with an explicit
`GIT_DIR`). Carried patterns that git's documentation does not define are kept and recorded as such: `core.longpaths` (Git for
Windows), `credential.*.username` (git documents the general `credential.<url>.*`), `submodule.*.path` (a `.gitmodules` key that
git never reads from config; harmless) and git-lfs's `lfs.url`, `lfs.pushurl`, `remote.*.lfsurl`, `remote.*.lfspushurl` (documented
in git-lfs-config(5), which the constant's comment names); likewise the never-carried `lfs.extension.**`, `lfs.customtransfer.**`
and `lfs.standalonetransferagent` match no key of git's own pages (git-lfs-config(5) documents them), so the fixture test cannot show
that they match anything and the constant's comment names their source. `extensions.noop-v1` (documented, for tests) is in neither list: it makes
the profile unavailable, which is right.

**Required markers** (H3-D63, changed by H3-D75). For every name `<d>` under which the repository's config defines any
`filter.<d>.*` key (except `lfs` when the user's values or pin d3 define it), the profile marks the filter required with no command.
git then refuses to add or check out a file whose attributes assign `<d>` ("clean filter '<d>' failed", V on 2.39.5 and 2.56.1),
instead of what it does with an undefined filter: commit the work-tree bytes as they are (V). In a git-crypt repository those bytes
are the plaintext, which autoship would push. The runner maps that failure to M12. A name the agent adds to or removes from the
repository's config between the build and git's read changes only whether the call fails or commits the agent's own work-tree
content, which the agent could commit anyway.

**Third review (the second critic's item 7, its probe P2, V on 2.47.3):** with the marker in `S/config`, every read that compares a
stat-dirty filtered file also fails: `status --porcelain=v2`, `diff --numstat <base> --`, `diff --name-only --diff-filter=U` and
`stash push` all exit 128 with "clean filter '<d>' failed". That broke the turn-end counts, the lock reconcile and snapshots of
honest git-crypt and nbstripout repositories, while owner answer e2 records that their turn-end counts keep running on raw content.
So the markers are **not** written into `S/config`; they are passed as row g of 3.6.1, `-c filter.<d>.required=true`, only to the
verbs that stage or check out. A read then sees an undefined filter and compares raw content, as e2 says. What such a repository's
user keeps and loses, exactly: turn-end counts, the lock reconcile, the phone's diff and the diagnostic report keep running on raw
content (ciphertext, unstripped notebooks), so a covered file can show as changed when the filter would have hidden the change;
**every** verb of row g stops with M12 when a covered file is changed or must be checked out: commits (ship, autoship, nvrsion
edits of covered files), integration's `stash push` when the target checkout has a changed covered file, a snapshot whose `add -A`
meets a changed covered file (the SDK's snapshot of that repository fails and is logged; Hydrangea keeps the last good snapshot), and
a new chat's `worktree add` (its checkout of a covered file). A repository whose covered files are unchanged and that needs no
checkout of them works as before. A user who defines the filter in the global config keeps it everywhere (H3-D62).

**How the list is kept closed and tested.** It is one constant, frozen with landing 1, derived from git's
`Documentation/config/*.adoc` at the ceiling (v2.56.0): every documented key is either carried (data that changes what git
writes, prints or transfers, and names no program and no file), never carried, or irrelevant to the app's verbs; the release that
raises the ceiling re-reads those pages, as it re-reads githooks(5). Tests: `carriedAndNeverCarriedAreDisjoint` (R1: no key of
the documented-key fixture, and no literal pattern of either list, is matched by both lists, except the overlaps that the constant's
comment names, each settled by the precedence rule above; after step 0b there is exactly one, `fetch.fsck.skiplist`, a file, under
the carried `fetch.fsck.*`, so `neverCarried` wins and it is never carried; check of step 0b's revision); `everyCarriedKeyHasAFixtureOrAReason` (R4: each carried key either has an honest
fixture in the equivalence suite or a one-line reason in the constant's comment why its effect is not visible to the app's verbs);
`unknownExtensionMakesProfileUnavailable`; and from the third review (the first critic's S3)
`everyDocumentedKeyIsClassified` (R4): every key of S0-14's list of keys documented at v2.56.0 is carried, never carried, or in a
third constant `HostGitProfileKeys.irrelevant` with a one-line reason, so a key in neither list fails the test instead of passing
unnoticed. **The lists, stated once** (dispatch check, H3-D108). `HostGitProfileKeys` has five constants. Three classify: every
documented key is matched by `carried`, by `neverCarried` or by `irrelevant` (the overlap of the first two only as named above).
Two change where a key comes from: `userFilesOnly` (keys that `carried` matches but that are taken from the user's system and global
files only) and `exemptOnly` (the e7 keys of 3.6.6, which `neverCarried` matches and which are carried for an exempt location only).
Where this plan says "the three lists" it means the three classifying constants. **Counts.** Step 0b reported 525 distinct keys
documented at v2.56.0, of which 162 carried, 81 never carried, 4 exempt only and 507 in neither; as counts of keys those figures
do not add up (754 against 525; they may mix list entries with keys, which the report does not say), its report does not reproduce
its key list, and they cannot be checked now. They are withdrawn: the counts are
fixed when part R6 generates the fixture (below), and R6 writes them into the fixture's header. Step 0b's finding stands in kind:
many documented keys were in no list, and the groups below classify them. `irrelevant` holds them by group, each group with its
reason: commands the app and the SDK never run
(`am.*`, `apply.*`, `blame.*`, `browser.*`, `clean.requireforce`, `column.*`, `completion.*`, `credentialcache.*`,
`credentialstore.*`, `difftool.*`, `fastimport.*`, `format.*`, `gitcvs.*`, `gitweb.*`, `grep.*`, `gui.*`, `guitool.*`, `help.*`,
`imap.*`, `instaweb.*`, `interactive.*`, `lsrefs.*`, `mailinfo.*`, `man.*`, `mergetool.*`, `notes.*`, `pull.autostash`, `rebase.*`
beyond the four carried, `remotes.*`, `replay.*`, `revert.*`, `sendemail.*`, `showbranch.*`, `stash.*` (output of `stash show`),
`tag.*`, `tar.*`, `uploadarchive.*`, `uploadpackfilter.*`, `versionsort.*`, `web.*`, `worktree.guessremote`, `fsmonitor.*`); output
formats the app does not parse or pins (`advice.*`, `color.*`, `diff.colormoved*`, `diff.dirstat`, `diff.statgraphwidth`,
`diff.statnamewidth`, `diff.wserrorhighlight`, `diff.srcprefix`, `diff.dstprefix`, `log.*`, `pretty.*`, the `status.*` display
keys, `merge.stat`, `rebase.stat`, `commit.status`, `commit.verbose`, `branch.sort`, `fetch.output`, `fetch.showforcedupdates`,
`sideband.*`, `promisor.quiet`, `core.notesref`, `core.alternaterefsprefixes`); speed or file layout only, with the same objects and
refs (`bitmappseudomerge.*`, `checkout.workers`, `checkout.thresholdforparallelism`, `commitgraph.*`, `core.commitgraph`,
`core.multipackindex`, the pack-window and cache limits, `core.preloadindex`, `core.fsyncobjectfiles`, `core.lockfilepid`,
`core.configlocktimeout`, `core.prefersymlinkrefs`, `core.maxtreedepth`, `gc.*` and `maintenance.*` (automatic runs pinned off),
`pack.*` but the carried `pack.compression`, `repack.*`, `reftable.*`, the `index.*` layout keys, `fetch.negotiationalgorithm`,
`fetch.parallel`, `fetch.unpacklimit`, `transfer.unpacklimit`, `push.usebitmaps`, `push.negotiate`, `submodule.fetchjobs`,
`diff.autorefreshindex`); keys the runner pins or flags (3.6.1, 3.6.2: `core.unsetenvvars`, `diff.ignoresubmodules`,
`diff.submodule`, `status.submodulesummary`, `submodule.recurse`, `fetch.recursesubmodules`, `push.recursesubmodules`,
`submodule.*.fetchrecursesubmodules`, `merge.verifysignatures`, `log.showsignature`, `diff.trustexitcode`, `diff.*.trustexitcode`);
driver data that matters only with a driver (`diff.*.binary|cachetextconv|wordregex|xfuncname`, `merge.*.name|recursive`; the user's
own drivers come with theirs, H3-D62); the server side of other repositories (`promisor.advertise|checkfields|sendfields|storefields`,
`transfer.advertiseobjectinfo|advertisesid|hiderefs`); repository creation with no location (`clone.*`,
`init.defaultsubmodulepathconfig`); branch and remote data the app does not use (`branch.*.deletemerged`, `remote.*.advertisedas`,
`remote.*.followremotehead`, `fetch.followremotehead`, `remote.*.negotiationinclude|negotiationrestrict`, `remote.*.serveroption`,
`push.pushoption`, `remote.*.skipfetchall`, `fetch.all`, `push.useforceifincludes`,
`submodule.alternateerrorstrategy|alternatelocation|propagatebranches`, `submodule.*.gitdir` (with
`extensions.submodulePathConfig`, which makes the profile unavailable)); `core.bare` (written by the builder, H3-D95); and the
protected or system-and-global-only keys above. A key of such a group that also names a program, a file or a transport is in
`neverCarried`, which wins. **Notation of these groups** (check of step 0b's revision): the group names above are step 0b's
shorthand; in the constant they are written in the matcher's five forms, so a section whose documented keys include ones with a
subsection is written `s.**`, not `s.*` (which matches only keys without a subsection), and `diff.colormoved*`, which is none of the
five forms, is written as its two keys `diff.colormoved` and `diff.colormovedws`. From git's documentation (D, not checked against
step 0b's fixture, which its report does not reproduce) that concerns at least `color.**`, `gc.**`, `maintenance.**`, `notes.**`,
`guitool.**`, `mergetool.**`, `difftool.**`, `uploadpackfilter.**`, `bitmappseudomerge.**` and `sendemail.**`; documented keys
that no group above names (for example `fsck.<msg-id>`, used only by `git fsck`, which the app does not run) go into the group whose
reason fits. The groups as listed are not shown to cover every documented key: `everyDocumentedKeyIsClassified` against the fixture
is what proves the classification complete, and part R6, which writes the lists, settles the exact entries against the fixture it
generates.

**The documented-key fixture** (dispatch check, H3-D108). One file, `Tests/NucleicCoreTests/Fixtures/git-config-keys.txt`, in the
`NucleicCoreTests` target, whose `Fixtures` folder is already a copied resource (`Package.swift`, `resources: [.copy("Fixtures")]`),
read with `Bundle.module`. **Owner: part R6**, the part that writes the key lists. R6's writer produces it in a Linux scratch
container: git at the newest release of the supported series (2.56.x, the ceiling; 2.56.1 when step 0b ran), built from source as
step 0b built it, then `git help --config`, which prints every configuration variable documented by that release (generated from the
same `Documentation/config*.adoc` that S0-14 read); lowercased in the section and name, `<placeholder>` kept as written and read as a
subsection, sorted, one key per line. A header of `#` lines names the git version, the command, the date and the counts (keys in the
file; keys each classifying list matches; keys in none, which must be 0). It is committed as a text fixture. R1's
`carriedAndNeverCarriedAreDisjoint` and R4's `everyDocumentedKeyIsClassified` read it; nothing writes it at test time. The SDK has no
copy: F's `profileKeyListsIdentical` keeps the SDK's lists equal to the app's.

**The default, and how the lists are kept current.** A key in neither `carried` nor `neverCarried` is **not carried**. The lists are
kept current by `everyDocumentedKeyIsClassified` (R4), which reads the fixture above and fails on any documented key that no
classifying list matches, or that `carried` and `neverCarried` both match outside the named overlaps above (`fetch.fsck.skiplist`);
the release that raises the ceiling regenerates the fixture the same way with that release's git, re-reads each new key against the
rule above, and adds it to a list. **A key that is not on the list** is dropped, and LOG13 counts it
(`dropped=`, never the name). Its effect is that git
uses its default for that key in app calls: **never a program run, but possibly a different result, and a different result can
itself leak** (third review, the second critic's item 8): a dropped key that changes what is staged makes the app commit, and
autoship push, something the user's own git would have left out. Those keys are handled, not dropped: `core.excludesFile` and
`core.attributesFile` are copied or make writes unavailable (above), `info/exclude` is copied, and the content-conversion keys are
carried. Every other dropped key changes how git writes or merges what is staged, never what is staged (for example a merge without
a repository-local `merge.renormalize`). A missing key is fixed by adding it in a release, after reading its documentation.

**How the keys are read** (unchanged from option R, except that the second file is this git directory's own `config.worktree`, read
only when `<C>/config` sets `extensions.worktreeConfig`, step 0b): the repository's two files are copied with
`SessionFileOpen.readRegularFile` (1 MiB) into an app-owned temporary file and read with `git config --file <copy> --null --list`
under `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null` and an app-owned empty working directory (`--file` follows no include;
`git config` runs no program, V). The user's system and global values come from the same `git config --show-scope --show-origin`
run as the user programs (3.6.5), extended to the carried keys and the driver definitions, with the same provenance rule (an entry
from a file inside an agent-writable root is dropped). The result is cached by the files' stamps and re-derived only when they
change. A file that cannot be read makes the profile unavailable (M11) rather than carrying nothing, because a missing
`core.autocrlf` or object format would mis-write. **The listing is parsed with valueless entries kept** (step 0b; H3-D88): git lists
an entry written with no `=` (`[rerere]` then a line `enabled`) as `rerere.enabled` and a NUL, with no newline and no value, and
reads it as `true` for a boolean; `HostGitReadRepository.parseListing` splits an entry at its first newline only when there is one,
and gives a valueless entry the value `nil`, never `""`.

**How `S/config` and `S/global` are written** (third review, the second critic's item 6; the first critic's G3.4). The carried values
are the agent's, and git allows a newline, `"` and `\` inside a value. An unescaped value such as `x`, a newline, `[core]`, a newline
and an `fsmonitor` line would inject a program key into the only config the profile reads and reopen every chain. So
`configText` and `globalText` write every entry as `\t<name> = "<value>"` under its own section header, with the value
double-quoted and `\` written `\\`, `"` written `\"`, a newline written `\n`, a tab written `\t` and a backspace written `\b`, which
are exactly the escapes git's parser reads inside a quoted value; a subsection is written `[<section> "<subsection>"]` with `\`
and `"` escaped as git's writer does. **An entry with no value is written as `\t<name>` alone, with no `=`** (step 0b; H3-D88): a
valueless `[rerere] enabled` or `[core] autocrlf` reads `true` in git, and written as `= ""` it read `false` (V, 2.39.5 and 2.56.1),
which would have turned CRLF conversion and rerere off in every app call for a user or a tool that writes valueless keys (`git config`
never writes one; people and other tools do). Step 0b confirmed the escaping against `config.c`'s parser at both tags and by a
round trip of values holding `"`, `\`, a newline, a tab, a backspace, `;` and `#`, leading and trailing spaces, a lone CR and a CR-LF,
UTF-8 and the empty value, and of a subsection holding `"`, `\`, `]`, `/`, a space and UTF-8: each read back byte-identical (V, 2.39.5
and 2.56.1). An entry whose subsection contains a newline or NUL, whose value contains NUL, or whose name
is not `[A-Za-z][A-Za-z0-9-]*` makes the profile unavailable (M11, reason `unwritable-entry`). After writing the temporary file and
before it is renamed into place, the builder lists it with `git config --file <tmp> --null --list` (no location,
`GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`, the empty working directory) and refuses (M11, the same reason) unless the
list equals the intended entries exactly, in order, byte for byte, a valueless entry matching only a valueless one (`nil` and `""`
are different); `config.worktree-carried` is listed and compared the same way. No call uses a file that failed this check. Tests
`valueWithNewlineCannotInjectKey`, `subsectionWithQuoteRoundTrips`, `builtConfigRoundTripsExactly` and, from step 0b,
`valuelessEntryWrittenAsBareName` (R1) and `valuelessKeyStaysValueless` (R4, real git: `[rerere] enabled` and a valueless
`core.autocrlf` in `<C>/config` read `true` through the profile).

**Not carried, and what that costs honest users** (stated plainly; owner answer a already accepts the program part):
- the repository's own filters (git-crypt, or nbstripout installed into the repository): every verb that stages or checks out a
  changed or needed covered file is refused with M12 from landing 1 (before, only after landing 2's check; owner answer e2): commits,
  integration's `stash`, snapshots that meet a changed covered file, and new chats (their checkout); reads count raw content (the
  required markers above). H3-1 restores them by pinning approved values. A user who defines the filter globally keeps it;
- the repository's own merge drivers: git uses its built-in merge for those paths, so an autoship or ship merge that the driver
  would have resolved stops with a conflict (a `merge=ours` with `merge.ours.driver=true` in the repository is the common case);
- the repository's own `branch.<b>.mergeOptions` (third review): an app merge that it would have resolved with `-X theirs` conflicts;
- the repository's own `http.*` keys (a per-repository proxy or CA file): fetch and push use the user's global ones; in a partial
  clone that has any, a verb that writes the work tree is refused up front with M13 (3.12.4);
- keys reached only through an `include.path` in the repository's config;
- `worktree.useRelativePaths`: new worktrees get absolute pointers, as git's default;
- a repository whose own `core.excludesFile` or `core.attributesFile` names a file inside another agent-writable folder: no app
  commit, stash, checkout or merge there (M11b) until the file is moved; counts keep running (third review, chain 29);
- a repository using `extensions.submodulePathConfig`, or an extension newer than the ceiling: every app git call there is refused
  (M11) until a release carries it (third review);
- a repository with a link among its common directory's children (a user who moved `.git/objects` to another disk and linked it,
  for example): every app git call is refused with M3's `linkBelowRoot` variant and LOG2 `link-below-root` (third review, chain 26). The user's
  own git keeps working; the repository works in Nucleic again once the link is replaced by the real directory;
- the repository's own lock timeouts above 5 seconds: capped (third review);
- from step 0b: a per-remote proxy (`remote.<name>.proxy`), from the repository or the user's global file, is not used by app
  fetches and pushes (the user's `http.proxy` is); pushes are not signed (`push.gpgSign`); a repository-local fsck setting is not
  applied to app fetches (the user's own is); app removal of a chat's worktree no longer asks git whether it is clean, the app checks
  it itself first (3.12.4; 8.4);
- for the turn-end counts, nothing beyond what option R already accepted, except that partial clones now keep their counts
  (`extensions.partialClone` and the promisor remote are carried, so git fetches a missing blob through `S`, with the user's global
  network settings, as H3-D73 decides).

#### 3.12.3 How a call runs

Environment: `GIT_DIR=<T>` (linked worktree) or `<C>` (main checkout), taken from the location of 3.5, which must have passed;
`GIT_COMMON_DIR=<S>`; `GIT_WORK_TREE=<W>`; `GIT_CONFIG_NOSYSTEM=1`; `GIT_CONFIG_GLOBAL=<S>/global`; and every pin and flag of 3.6.
What git then reads, and from where (V on 2.39.5 unless marked; this revision added 2.47.3 and 2.56.1 for every row it probed):

| Item | Read from | What an agent can still do |
|---|---|---|
| repository config | `S/config` of the call's git directory, and its `config.worktree-carried` (step 0b) | nothing (V: `core.fsmonitor`, filters, a merge driver and configured hooks with decoy keys for eight events in `<C>/config`, and `core.fsmonitor` in `<T>/config.worktree`, ran nothing for any profiled verb on 2.39.5, 2.47.3 and 2.56.1) |
| system and global config | none, and `S/global` | nothing |
| hooks | none | nothing (V: markers in the hooks directory for six events did not run) |
| `info/attributes` | `S/info` (none) | nothing (V) |
| `.gitattributes` in the tree | the work tree | assign drivers: a driver only the repository defines is required and undefined, so the call fails (M12); a driver the user defines globally runs (open point 10.11); `text`, `eol`, `working-tree-encoding`, `ident` and `binary` change content as they do for the user's own git |
| `.gitmodules` in the tree | the work tree | `submodule.<name>.ignore=none` there beats pin a17 for `commit` with nothing to commit and for `stash push` (chain 23): closed for `commit` by `--allow-empty` after the runner's pre-check (step 0b: the nothing-staged check alone missed nvrsion's pathspec commit), and for `stash push` when the index holds no gitlink; with a gitlink, refused (owner question i, 3.12.4) |
| index | `<GIT_DIR>/index`, or part K0's checked copy for app commits. **Corrected:** not read-only for reads; porcelain `diff` against the work tree rewrites it under `GIT_OPTIONAL_LOCKS=0` (chain 25, 3.3), as the user's own git does; no hook runs | data: wrong or missing entries; an entry that climbs out of the work tree is refused by K0 for commits (3.14). A split index's shared file is read from `GIT_DIR` |
| `HEAD`, `ORIG_HEAD`, `MERGE_HEAD`, `AUTO_MERGE`, rebase and sequencer state, `logs/HEAD`, `FETCH_HEAD` | `<GIT_DIR>` | data |
| refs, `packed-refs`, reftable | through `<GIT_DIR>/commondir` (finding 19) | data: wrong counts, a failed command, or the ref redirection of 3.5.4 |
| objects | `S/objects` → `<C>/objects` | data |
| git-lfs as a filter (user defines LFS) | reads `S/config`, `S/global` and the tree's `.lfsconfig` | `lfs.extension.*` in `<C>/config` is not read; git-lfs 3.3 ignores unsafe `.lfsconfig` keys (V, N1); other git-lfs versions U (drill O10) |

**Submodules.** A child `git status` inside a submodule clears `GIT_DIR` and reads the submodule's own config. The profile relies on
`--ignore-submodules=dirty` (3.6.2) and pin a17 to prevent that child; owner answer c keeps the flag. The `.gitmodules` form of
chain 23 is the one way left to start it, through `commit` with nothing to commit (with or without a pathspec, step 0b) and through
`stash push` (V on 2.39.5 and 2.56.1 through the profile, the first critic's G4.3, and step 0b for the pathspec commit); 3.12.4
closes both race-free. (`worktree remove` without `--force` starts a third such child, `status --ignore-submodules=none`; the app
no longer runs that form, 3.12.4.)

#### 3.12.4 Writes through the profile

- **Objects, refs, reflogs, per-worktree state.** As the table above says, and V: across the matrix of 3.12.5 the objects, refs,
  reflogs, admin directories, `HEAD` files, index entries, status and work-tree bytes produced through the profile were identical to
  those of plain git on the same inputs, except for the items below (config, worktree pointers, and the verbs the profile refuses).
- **Config writes, and the config replay** (part R6). A command that writes config writes `S/config`, not `<C>/config` (V: `push -u`
  and `branch --track` wrote `branch.<b>.remote` and `branch.<b>.merge` into `S/config` only). The app's config-writing calls are
  `push -u` (`AppStore.swift` 4282 and 33932, `WorktreeManager.swift` 1206 and 1285), `branch --track` (`WorktreeManager.swift:401`),
  `remote add|set-url|rename|remove` (`GitRemotes.swift` 142-162, `ProjectCloner.swift` 220-222, `AppStore.swift` 4277-4279, the SDK's
  `HydrangeaProjectMaterialization.swift:805`) and `worktree add -b <b> <path> <remote-tracking ref>` (`AppStore.swift:29297`, through
  `branch.autoSetupMerge`). **Step 0b** (S0-10, C at `8518b99e8`, S: the places in git's source that write repository config) confirmed
  the list and added two calls it lacked: `branch -d|-D <b>` (`WorktreeManager.swift` 359, 1514 and 1841; `AppStore.swift:9186`),
  which deletes the `branch.<b>` section, and `checkout <name>` in `mergeDir` (`WorktreeManager.swift:946`), which git's guess turns
  into a new branch with upstream config when only `origin/<name>` exists (normally `<name>` is a local branch). Both take the per-`C`
  actor and the journal like the rest (3.12.2). `fetch`, `merge`, `commit`, `stash`, `rebase`, `reset`, a path `checkout` and `push`
  without `-u` write no config (S); the app's `push -u origin <sha>:refs/heads/<b>` sets no upstream for a SHA source. The `AppStore.swift`
  lines above were found about 5 to 96 lines later in step 0b's tree, which held other workers' uncommitted edits (4282 at 4287,
  33932 at 34028, 4277-4279 at 4282-4284, 29297 at 29302); S0-7 re-reads them at dispatch (5.9). So, for every profiled call, the runner lists `S/config`'s entries before the call and again after it
  succeeds, and for each **carried** key whose values changed computes the change (`--unset-all`, then `--add` per value in order).
  `git config --file` has no form that writes a valueless entry, so a change whose new values hold one (step 0b; H3-D88) is applied
  only when the old values are a prefix of the new ones and every appended value has a value: then as `--add` of the appended
  values, which leaves the valueless entries already in the file as they are; otherwise the replay gives up (LOG18
  `replay=lost`) (check of step 0b's revision: `--add` cannot append a valueless value either). git's own config writers never write a valueless entry, so this arises only for a key that someone wrote valueless
  and that git then changed.
  **How the change is applied** (third review: the first critic's M4 and the second critic's items 4 and 5; chain 28). Never by
  `git config --file <C>/config`: git's lock file follows a linked `config` and writes the link's target (V, 2.39.5 and 2.56.1:
  `--add branch.main.remote origin` with `<C>/config` a link to the user's `.gitconfig` added the key to the `.gitconfig`). Instead,
  and only after the after-call identity check of 3.5.4 has passed:
  1. open `C` with `O_DIRECTORY | O_NOFOLLOW` and compare its identity with the location's (`HostGitDescriptorFiles.openDirectory`);
  2. take git's own lock: `openat(C, "config.lock", O_CREAT | O_EXCL | O_NOFOLLOW)`, retried every 50 ms for up to two seconds as
     K0 does, then given up (the change is lost, LOG18 `replay=lost`);
  3. read `config` relative to that descriptor (`openat` with `O_NOFOLLOW`, a regular file of at most 1 MiB); a link or anything
     else gives up as in step 2;
  4. write those bytes into an app-owned copy under `<dataRoot>/host-git/replay/<UUID>` and apply the change to the copy with
     `git config --file <copy>` (no location, `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`, the empty working directory);
  5. write the copy's bytes into the held `config.lock`, `fsync` it, and `renameat(C, "config.lock", C, "config")`, which replaces
     the entry `config` and never writes through it; on any failure `unlinkat` the lock.
  Holding git's lock keeps an honest concurrent `git config` by the agent out; an agent that ignores the lock changes only what the
  replay overwrites, inside its own repository. **A renamed subsection keeps the user's keys** (the second critic's item 5): `S/config`
  holds only carried keys, so `remote rename old new` (`GitRemotes.swift:149`, a user action) made the replay `--remove-section
  remote.old` on the real config, which dropped every uncarried `remote.old.*` key (`proxy`, `followRemoteHEAD`, `skipFetchAll`, …)
  where plain git moves them all. So when subsection `X` vanished and `Y` appeared and the call was `remote rename X Y` (or `branch
  -m|-M X Y`, which the profile refuses today, below), the replay first runs `--rename-section <section>.X <section>.Y` on the copy,
  then applies only the carried keys whose values differ; `--remove-section` is used only for `remote remove` and `branch -d|-D`. Only
  carried keys are replayed, so the replay cannot write a program key into the repository. `ProjectCloner.initRepo`'s `config
  user.name`/`user.email` reads are inert queries; nothing else in the app sets config directly. `S/config` is refreshed from
  `<C>/config` at the next call, because its stamp changed.
- **A replay or fix-up across a crash** (the first critic's S4). A replay lost to a crash or a failure between the command and the
  after-step is lost for good, because `S` is refreshed from `<C>/config` (materialisation's `remote add origin`, `push -u`'s
  upstream). So for a call on S0-10's config-writing list the runner writes its before-listing to
  `<dataRoot>/host-git/journal/<repository hash>` (a new file, mode 0600) before the spawn and removes it after the replay (or, when the identity check of 3.5.4 failed, without one: the replay is lost and
  the entry is cleared); while a
  journal entry exists, `S/config` is not refreshed. From step 0b there is one `S` per git directory, so the entry also records
  which `S` the call ran in (`HostGitReplayJournal.record(…, profileDirectory:)`; dispatch check, H3-D105): the pending replay is
  computed against that `S/config`. At launch (`recoverInterruptedGitOperations`, part J's line) and before the next profiled call in
  that repository, a pending entry is replayed against the current `S/config` by the same steps, under the repository lock
  (`HostGitLaunchRecovery.completePendingReplay`, R6's function, which the runner (R2) and the launch call both use). A missed
  fix-up leaves a worktree whose `.git` names `S`, which 3.5.1 refuses for ever, so at launch the fix-up runs for every recorded
  worktree of every recorded project: part J loads the sessions (`database.loadAllSessions()`) and passes each session's
  `worktreePath` with its project's root to `HostGitLaunchRecovery.run`, which rewrites a `.git` naming `<P>/<s>/worktrees/<n>`, for
  any one-component `<s>` under the repository's folder `P` (the `S` of whichever git directory ran the `worktree add`), to
  `<C>/worktrees/<n>` by the fix-up's descriptor method (`HostGitProfile.fixUpWorktreeAtLaunch`). The `config.worktree` copy of the
  next bullet is not repeated at launch: the calling git directory is no longer known, so a crash between a `worktree add` and its
  fix-up in a repository with `extensions.worktreeConfig` leaves the new worktree without the copied keys (its sparse settings, for
  one): data only, and only after a crash inside that window (H3-D105). Tests
  `replayCompletesAfterCrash`, `fixUpRunsForRecordedWorktreesAtLaunch` (R6), `launchRecoveryCompletesPendingReplayAndFixesUp` (J).
- **Worktree administration, and the pointer fix-up** (part R6). `worktree add` through the profile writes the admin directory
  through `S/worktrees` into `<C>/worktrees` with the same bytes as plain git (`commondir` is `../..`, `gitdir` names the new
  worktree), but git 2.39.5 and 2.47.3 write the new worktree's `.git` file as `gitdir: <S>/worktrees/<name>` (V), while 2.56.1 writes
  `<C>/worktrees/<name>` (V). The location rule would then refuse every later call there. **The fix-up, as the third review
  specified it** (the first critic's M3, the second critic's item 3; chain 27). The revision's fix-up read `<C>/worktrees/*/gitdir`,
  which agents write, and rewrote each `.git` file they named with `SessionFileOpen.replaceEntry`, a bare `rename(2)` by path
  (`SessionFileOpen.swift:376-378`), so a parent folder swapped for a link between the read and the rename landed a `.git` naming the
  agent's admin directory in any folder the user can write, and the user's own git there then runs the agent's `core.fsmonitor`.
  So after `worktree add <path>` or `worktree move <old> <new>` the runner fixes **only the path it passed** (`<path>` or `<new>`),
  never a path read from a `gitdir` file: it applies 3.5.1 step 3's link-free walk to that path, opens it with
  `O_DIRECTORY | O_NOFOLLOW`, compares its identity with the walk's result, reads `.git` with `openat(O_NOFOLLOW)` (a regular file
  of at most 4096 bytes), and, when the content is `gitdir: <S>/worktrees/<n>`, writes `gitdir: <C>/worktrees/<n>` and a newline (the
  bytes 2.56.1 writes) to a temporary entry and `renameat`s it onto `.git`, both relative to that descriptor (V: after the rewrite,
  plain git's `status` in the new worktree and `worktree list` were correct on 2.39.5; step 0b: `gitdir: <S>/worktrees/<n>` on 2.39.5
  and 2.47.3, `<C>/worktrees/<n>` on 2.56.1, V). In a repository with
  `extensions.worktreeConfig`, plain `worktree add` also copies the calling worktree's `config.worktree` into the new admin directory
  and then removes `core.bare` from the copy **only where it is `true`**, and every `core.worktree` (S: `copy_filtered_worktree_config`
  in `builtin/worktree.c`, read in step 0b at v2.39.5 and v2.56.0); git makes the copy only when `extensions.worktreeConfig` is in
  the config it read, which `S` never carries, so through the profile it does not (V: the sparse fixture lost it). The fix-up
  therefore does that copy, with exactly git's filter, from the calling git directory's `config.worktree` (`<T>/config.worktree`, or
  `<C>/config.worktree` from the main checkout) into `<C>/worktrees/<n>` opened `O_DIRECTORY | O_NOFOLLOW`
  relative to a descriptor of `<C>/worktrees` (itself checked by step 5a), only when that admin directory's `gitdir` names
  `<path>/.git`, and by the same temporary-entry-and-`renameat` method. (`copy_sparse_checkout`, which copies
  `info/sparse-checkout` when `core.sparseCheckout` is on, runs inside git and reads the calling git directory's `S`, which carries
  that worktree's own sparse keys from step 0b, H3-D87.)
- **`worktree remove` runs only with `--force`, after the app's own check** (step 0b; H3-D90; 8.4). Without `--force`, `worktree
  remove` checks the worktree with a child `git status --porcelain --ignore-submodules=none`, which gets `GIT_DIR=<path>/.git` and
  `GIT_WORK_TREE=<path>` on top of the inherited environment. **That child keeps `GIT_COMMON_DIR`** (step 0b: S at both tags; V on
  2.39.5, 2.47.3 and 2.56.1: through the profile, with a clean-filter and an fsmonitor marker in `<C>/config` and a stat-dirty
  filtered file, no marker ran, and the worktree was removed although it held an untracked file because `status.showUntrackedFiles =
  no` was in `S/config` only; without that key in `S/config` git refused), so the child reads the **calling** git directory's `S`, not
  the removed worktree's own keys. In the plain location the same call ran the repository's clean filter: the app's
  `worktree remove` without `--force` runs a repository program today. Two residuals remain inside one call (S, not probed): the
  child reads `<path>/.git` itself, a pointer the location rule never checked, after git's own validation; and its
  `--ignore-submodules=none` starts a grandchild `status` in a submodule populated after git's `validate_no_submodules` looked, which
  reads that submodule's own config and runs its filter. `--force` removes the child and both residuals. So the profile refuses
  `worktree remove` without `--force` (`verbRefusedInProfile`, LOG2 `profile-verb`), and part R7 changes the app's three such calls
  (`WorktreeManager.removeWorktree`'s reclaim at 1764 and its plain removal at 1804, and `GitPromotionSafety`'s adoption of a legacy
  workspace at 352) to run `GitOperationSafety.probe` in the worktree first, in that worktree's own profile, and to run
  `worktree remove --force` only when the probe found it settled and clean (`status --porcelain --untracked-files=all` empty, C,
  `GitOperationSafety.swift`; git's own check also refuses any untracked file, and the two differ in that the probe, profiled, gets
  `--ignore-submodules=dirty` while git's child looks inside submodules) and, for the reclaim, at the committed head as today; otherwise the call
  fails with git's own wording ("contains modified or untracked files, use --force to delete it"). The reclaim already forced a
  removal on exactly that probe after git refused (C), so for it only the first, child-starting attempt goes. What changes for honest
  users: the probe ignores edits inside a submodule's work tree (owner answer c), so a chat worktree whose only changes are inside a
  populated submodule is removed where git without `--force` refused it; 8.4 puts that to the owner. The SDK's removals already pass
  `--force` (`LaneWorktree.swift:172`, `TransferRepository.swift:169`). After a successful removal the runner removes that git
  directory's `S` (3.12.2). Tests `worktreeRemoveWithoutForceRefusedInProfile` (R2), `removalProbesThenForcesAndNeverStartsGitsCheck`
  (R7), `worktreeRemoveRunsWithForceOnly` (R4, which replaces `worktreeRemoveChildRunsNoRepositoryProgram`).
- **No host `worktree repair`** (chain 27). With an admin directory an agent wrote, whose `gitdir` names another folder,
  `git worktree repair`, with or without path arguments, plain and through the profile, wrote a `.git` file there naming the agent's
  admin directory (V, 2.39.5 and 2.56.1), and the user's own `git status` anywhere below it then ran the repository's
  `core.fsmonitor` (V, 2.56.1). So the profile refuses `worktree repair` (`HostGitRefusal.verbRefusedInProfile`), and
  `ProjectRelocator.repairGit(newRoot:worktreePaths:)` no longer runs it: for each recorded worktree path it writes that path's
  `.git` (`gitdir: <newRoot>/.git/worktrees/<id>`) and the admin directory's `gitdir` (`<path>/.git`) itself, by the descriptor method
  above, where `<id>` is the admin directory whose old `gitdir` named the worktree's old path (read relative to a descriptor of
  `<newRoot>/.git/worktrees`, compared with the recorded old path, never used as a path to write). Entries of worktrees the app does
  not record are left as they are, for the user's own `git worktree repair` (part R7).
- **No host `worktree prune`** (the first critic's M2; chain 26). git's prune recursively deletes every entry of
  `$GIT_COMMON_DIR/worktrees` whose `gitdir` is missing or names a missing path, and it follows `<C>/worktrees` when that is a link
  (V, 2.39.5 and 2.56.1, plain and through the profile: a link to a folder holding `docs/` and `photos/` lost both). Step 5a cannot
  close a swap during the call, so the profile refuses `worktree prune`, and the app's and the SDK's prune calls
  (`WorktreeManager.swift` 1812 in `removeWorktree`, 1937 in `restore`, 1985 in `reconcile`; `NvrsionTrunk.swift:118` in
  `ensureTrunk`; `ProjectRelocator.swift:314` in `repairGit`; SDK `HydrangeaNodeLanes.swift:9192` in `removeStagedTree`,
  `HydrangeaLaneAdoption.swift:254` in `detach`, `LaneWorktree.swift` 86, 176 and 203 in `attach`, `remove` and `unlink`) become
  `HostGitWorktreeAdmin.prune(location:path:dataRoot:)`: it opens `<C>/worktrees` with `O_DIRECTORY | O_NOFOLLOW` (identity equal to the one
  step 5a took) and removes only the admin directory whose `gitdir` names `<path>/.git`, and only when `<path>` no longer exists
  (git's own condition), recursively with `unlinkat` relative to descriptors opened `O_NOFOLLOW`, never following a link inside it.
  `reconcile` calls it for each listed worktree path that no longer exists; `repairGit`'s prune is dropped (the repair above leaves
  nothing stale for recorded worktrees). The same functions' direct removals of an admin directory by path
  (`removeWorktree`'s `removeItem(atPath: adminDir)`, the SDK lanes' `removeItem(atPath: admin)` with `admin` read from a lane's
  `.git` file) become `HostGitWorktreeAdmin.removeAdminDirectory(location:named:dataRoot:)`, which accepts only a single component under
  `<C>/worktrees`. Both functions also remove that admin directory's `S` (3.12.2). **Step 0b** (S0-15, C) confirmed the prune and
  repair calls listed here exactly, and found **four more by-path removals or writes of an admin directory**, each with an
  agent-influenced path: `GitPromotionSafety.removeWorkspace` (`GitPromotionSafety.swift:762`, `removeItem(atPath: admin)` with `admin`
  from `registeredAdminDirectory`, which matches agent-written `gitdir` back-links): part R7, becoming
  `HostGitWorktreeAdmin.removeAdminDirectory`; `LaneWorktree.dropStaleEntries` (`LaneWorktree.swift:189`, children of
  `<common>/worktrees` chosen by their agent-written `gitdir`) and `LaneWorktree.unlink` (`:200`, `admin` read from the lane's `.git`
  file and checked by `isRegistryEntry` through `realpath`): part R8, becoming `HostGitSDKWorktreeAdmin.removeAdminDirectory`; and a
  by-path **write**, `LaneWorktree.pointAdmin` (336-340), which writes `<admin>/gitdir` with an atomic `Data.write` where `admin` comes
  from the lane's `.git` file with no registry check, called by `clearMovingLock` (157), by `move` (143) and by `attach` (84): part R8, becoming
  `HostGitSDKWorktreeAdmin.writeGitdir(commonDirectory:named:pointingAt:)`, which writes only into a direct child of the `worktrees`
  folder of a common directory that passes the SDK's structural rule and step 5a (3.5.3), through descriptors, with no public
  signature changed. (The same file's creation and removal of `locked` files in an admin directory read from a lane's `.git`, at
  five more sites, is decided: part R8 takes them, by descriptor, with the registry check; H3-D100, open point 10.26; through
  `HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory:named:contents:)` and `removeLockedFile(commonDirectory:named:)`, 4.2,
  H3-D107. `attach`'s own `pointAdmin` call, at `LaneWorktree.swift:84`, is a third caller of `pointAdmin` and goes to
  `writeGitdir` with the other two.)
- **Verbs the profile refuses** (`HostGitRefusal.verbRefusedInProfile(argument:)`, LOG2 `profile-verb`): the shallow-writing flags
  (below, as first written); `worktree prune` and `worktree repair` (above); and `branch -m|-M|--move` (this pass's probe, V on
  2.47.3: renaming the main checkout's branch from a linked worktree makes git rewrite the main worktree's `HEAD` by lock and rename,
  which replaces the `S/HEAD` link with a file and leaves `<C>/HEAD` naming the old branch). The app runs none of them through a
  runner after this revision (C: no `branch -m` call exists). **Step 0b adds** `worktree remove` without `--force` (above) and the
  `commit` forms that the pre-check of the next bullet does not decide (`-a`, `--all`, `-i`, `--include`, `--amend`, `-p`,
  `--patch`, `--interactive`, `--dry-run`, which always runs the work-tree status, `--fixup`, `--squash`, `-c`, `-C`); the app and
  the SDK run none of them (C, at `8518b99e8`: the app's commits are `-m` commits on the index, nvrsion's per-edit commit with
  `--pathspec-from-file`, and `initRepo`'s `--allow-empty`; the SDK spawns no `commit`).
- **Chain 23, closed race-free** (the first critic's S1 and G4.3; corrected by step 0b, H3-D89). A `commit` with nothing to commit
  starts the submodule child of chain 23. As first written the runner ran `diff --cached --quiet` first, and only for a `commit` with
  no pathspec. **Step 0b found that not enough** (V, 2.39.5 and 2.56.1, through the profile with every pin; a superproject with a
  submodule `sm`, `.gitmodules` `submodule.sm.ignore = none`, a clean-filter marker in the submodule's own config and its
  `.gitattributes`, a stat-only change in the submodule, nothing to commit): `commit -m x`, nvrsion's form
  `commit -m x --pathspec-from-file=<f> --pathspec-file-nul` and `commit -m x -- a.txt` each exited 1 **and ran the marker**;
  `commit -a -m x` exited 1 and ran none; `commit --allow-empty -m y`, with or without the pathspec, made an empty commit and ran
  none. nvrsion's per-edit commit (`NvrsionTrunk.land`, `NvrsionTrunk.swift:177-181`, through `runPathspecFile`,
  `GitRunner.swift:224-235`) is exactly the excluded form, and it runs at every agent edit with no user action. And no index pre-check
  can decide a pathspec commit race-free: git decides whether there is anything to commit from a temporary index built from `HEAD`
  and the **work-tree** content of the paths (S, `builtin/commit.c` `prepare_to_commit`, both tags), which the agent can change
  between any pre-check and the commit. What is race-free is that git starts the child only when it has nothing to commit **and**
  `--allow-empty` is absent. So the runner (part R2) does this for every `commit` the app spawns:
  1. a `commit` that already carries `--allow-empty` runs as it is;
  2. a form the next steps do not decide is refused (the list in the previous bullet);
  3. **an index commit** (no pathspec): `diff --cached --quiet` (profiled, with `--ignore-submodules=dirty`) decides;
  4. **a pathspec commit** (paths after `--`, `-o`/`--only` with paths, or `--pathspec-from-file`): `diff --quiet HEAD -- <paths>`
     (profiled, with `--ignore-submodules=dirty`), batched through `runSpliced`, decides; the paths are the call's own (`runPathspecFile`
     has them in memory; the runner wrote the file). `diff` refuses `--pathspec-from-file` (step 0b: exit 129 on 2.39.5 and 2.56.1),
     so the paths go on the command line in batches; if any batch exits 1 there is something to commit;
  5. when the pre-check exits 0 the runner returns status 1 and git's `nothing to commit, working tree clean` without spawning
     `commit`; when it exits 1 the runner spawns `commit` with `--allow-empty` inserted after the verb (3.6.2); any other exit returns
     the pre-check's failure without spawning `commit` (a pathspec commit on a branch with no commit yet is one: `diff HEAD` cannot
     run there; the app makes none, because nvrsion's trunk starts from a base commit, C).
  The forms of step 2 are recognised among the arguments **after** the verb only: every app commit carries global `-c` options
  before the verb (`commitFlags`, Managed Git's signing flags), which are not `commit`'s `-c <commit>`. The pre-check runs with the
  call's own working directory, location and caller environment, `GIT_INDEX_FILE` included, so that an index commit through K0's
  checked copy (3.14) is decided against the index it will commit (check of step 0b's revision).
  A race lost between the pre-check and the commit yields an empty commit, which is data; git never reaches the status that starts
  the child. A `stash push` starts the
  child only for a gitlink (`160000`) entry in the index, and K0's `GitIndexFile` parses the index: when it holds none, the stash
  runs; when it holds one, the runner refuses it (M14; owner question i, answered a on 2026-11-16), so chain 23 is closed for it
  (step 0b, S: `stash push` compares the work tree without the command-line override, and its own children inherit
  `GIT_COMMON_DIR=S`). Tests `nothingStagedCommitNeverSpawnsCommit`, `pathspecCommitWithNothingToCommitNeverStartsSubmoduleChild`
  (step 0b: nvrsion's argv, with the fixture above, real git), `commitGetsAllowEmptyOnlyAfterPrecheck`,
  `stashWithGitlinkRefusedWithoutGitlinkRuns` (R2).
- **Partial clones: writes that would fail half-way are refused before they start** (the first critic's G2.2.4). The profile
  carries `extensions.partialclone` and the promisor remote, so a missing blob is fetched through `S` (H3-D73). That fetch differs
  from plain git's in two ways: `GIT_ALLOW_PROTOCOL` refuses a promisor that is a folder or a `file://` URL, and the repository's own
  `http.*` keys (a proxy, extra headers) are not carried. Either makes a merge or checkout fail after it has written part of the work
  tree (V on 2.54.1 with S not carrying the promisor: `merge` wrote `new/name.txt`, then failed). So for a partial clone (the carried
  `extensions.partialclone` is set) the runner refuses, before spawn, a verb that writes the work tree from objects (`checkout`,
  `switch`, `restore`, `reset --hard|--merge|--keep`, `merge`, `rebase`, `cherry-pick`, `revert`, `stash apply|pop`, `read-tree -u`,
  `worktree add` without `--no-checkout`) when the promisor's URL, after the carried `insteadOf` rewrites, is not `https`, `ssh` or
  `http`, or when the repository's config holds any `http.*` key; message M13, LOG2 `partial-clone`. Otherwise the write runs and,
  when the network fails, fails as plain git's would. Test `partialCloneWriteRefusedUpFrontOnlyWhenFetchCannotMatchPlainGit` (R2).
- **After-call link check.** The runner `lstat`s `S`'s links, `HEAD` included, after every profiled call; one found replaced by a
  file or directory is rebuilt and logged (LOG18 `links=rebuilt`, with `head=replaced` when it was `S/HEAD`, which no verb the app
  runs should cause; the soak's count of it shows whether another verb does).
- **The agent's git at the same time.** The agent runs its own git against the real directories. The profile shares every lock
  with it as plain git does: `index.lock` in `GIT_DIR`, ref locks and `packed-refs.lock` in `C`, objects by temporary file and
  rename (V: a held `<C>/refs/heads/<b>.lock` and a held `<T>/index.lock` made the profile's `commit` and `add` fail exactly as plain
  git's; no deadlock, because git never waits on a lock beyond `core.filesRefLockTimeout` and `core.packedRefsTimeout`, which are
  capped, the first critic's G2.4). The one file it does not share is `config`: the command writes `S/config`, and the replay then
  takes `<C>/config.lock` like any writer.

#### 3.12.5 Evidence, and the tests that keep it true

**Probed in this revision** (V, scratch container, throwaway repositories, git 2.39.5 and 2.56.1 built from source and the image's
2.47.3). Repository kinds: plain; `core.autocrlf=true` with `* text=auto` and CRLF content; `sha256`; reftable (2.47.3 and 2.56.1);
cone sparse checkout with `extensions.worktreeConfig`; split index; packed refs. Operations, in a linked worktree and in the main
checkout: `add -A` and `commit`, `stash push` and `pop`, branch and commit, `merge --no-ff`, a conflicting merge with
`merge.conflictstyle=diff3` and `merge --abort`, `rebase`, `branch -D`, `update-ref`, `worktree add -b` from both, `push -u` to a
local bare repository (with `file` allowed), `branch --track`. Each sequence ran once with the plain location and once with the
profile from identical copies, and every file was compared. Identical, except: `<C>/config` (the replay's job), the new worktree's
`.git` on 2.39.5 and 2.47.3 (the fix-up's job), the sparse kind's new `config.worktree` (the fix-up's job), and reftable table file
names (random by design). Hostile repository (hooks-directory markers for six events; configured hooks for eight events with decoy
keys; `core.fsmonitor`; a filter assigned in `.gitattributes` and `info/attributes`; a merge driver): no marker in the profile for
`add`, `commit`, `stash`, `merge`, `rebase`, `worktree add`, `push`, `update-ref`, `diff --numstat`, `status`, `remote add`, `fetch`,
`remote rename`, `remote remove`, on all three versions; the same `diff` in the plain location ran the markers (the probe was live).
An undefined repository filter: raw bytes staged; with the required marker: `add` refused. rerere through the dangling link: works.
**Not probed** in this revision: shallow fetches, git-lfs through the profile for writes, submodule operations, Windows, Apple's git
(drill O4b). **Probed by step 0b** (2026-11-16, V on 2.39.5 and 2.56.1, the first also on 2.47.3): a partial clone's lazy fetch
through `S` (`blob:none` over local smart HTTP, `S/config` carrying `extensions.partialclone` and the promisor remote: `cat-file -p`
of a missing blob, `diff --stat HEAD~ HEAD` and `reset --hard` each fetched through `S` and succeeded, nothing new appeared in `S`,
`<C>/config` unchanged; confirms H3-D73); `worktree remove` and `move` (3.12.4: the remove child keeps `GIT_COMMON_DIR`; `move` needs
no fix-up); `GIT_OBJECT_DIRECTORY` with a local push and a relative alternates entry (3.6.4); reftable's branch guards (3.12.2);
and the four contradictions it applied: a merge in a sparse linked worktree through another worktree's `S` (3.12.2), a valueless key
(3.12.2), a bare location (3.12.2), and nvrsion's pathspec commit (3.12.4).

**Probed by the third review** (V; the first critic on 2.39.5, 2.54.1, 2.56.1 and `master` built from source, the second on 2.47.3,
this pass on 2.47.3). Writes through the layout were byte-identical to plain git on 19 repository kinds on three versions:
ordinary; linked worktree; shallow; SHA-256; cone sparse checkout; sparse settings in `config.worktree`; `core.autocrlf=true` in
the repository and `input` globally; `core.ignorecase`; `core.filemode=false`; executable bits; symlinks; LFS pointers with and
without git-lfs; a merge in progress; a stash present; `core.logAllRefUpdates=always`; `merge.renormalize`; reftable in the main
checkout and a linked worktree; a submodule. Refs, reflogs, the stash, `ORIG_HEAD`, `MERGE_*` and the index landed in the real `C`
and `T`, never in `S`. The preconditions those runs needed and that this plan now meets: the identity keys carried (without them
every commit, merge and stash failed "Author identity unknown"); `S/HEAD` a link (a placeholder naming another ref broke the branch
guards); `S/worktrees` a link (without it a linked worktree's guards and `worktree list` were lost); a partial clone either fetching
through `S` or refused before a work-tree write (3.12.4). The guard probe of this pass, the main checkout on `main` and a linked
worktree on `wt`: `checkout wt` and `branch -D wt` from the main checkout, and `checkout main` and `branch -D main` from the linked
worktree, were refused exactly as plain git refused them, `branch -f main` was refused, `rebase` and `checkout` of the current
branch ran, and only the path in git's messages named `S`; `branch -m main main2` from the linked worktree replaced `S/HEAD` with a
file (3.12.4). Which verbs must **not** go through `S`: none of the guarded ones, once `S/HEAD` and `S/worktrees` are links; git's own
other-worktree guard then reads the real `HEAD` files through them, as in the plain location. The verbs refused in the profile
instead are `branch -m|-M|--move`, `worktree prune`, `worktree repair` and the shallow-writing flags (3.12.4). The second critic's P2:
with the required marker in `S/config`, `status`, the two turn-end diffs and `stash push` failed on a stat-dirty filtered file, which
is why the markers moved to the argv of staging verbs (3.12.2).

**Failure modes that could corrupt or mis-write a repository, and the test that proves each does not happen** (R4 unless named;
the equivalence tests compare `for-each-ref`, reflogs, `cat-file --batch-all-objects --batch-check`, `ls-files -s`, the work tree's
bytes and the admin directories' bytes between plain git and the profile, on the test machine's git, and on the Linux pass with the
container's git):

| Failure mode | Test |
|---|---|
| objects, refs or reflogs differ from plain git's | `writeProfileMatchesPlainGitAcrossRepositoryKinds` (the kinds and operations above) |
| a new worktree's pointer names `S` | `worktreeAddThroughProfileMatchesPlainGit`; `pointerFixUpRewritesOnlyPointersNamingS` (R6, pure, with constructed files) |
| a config write is lost | `pushSetUpstreamReplayedIntoRepositoryConfig`, `remoteRenameAndRemoveReplayed`, `trackingBranchReplayed` |
| the replay writes a program key | `replayNeverWritesKeysOutsideCarried` (R6, pure) |
| a path query answers with `S` | `commonDirQueriesRunInPlainLocation` |
| an honest file is committed with the wrong bytes | `crlfRepositoryCommitsIdentically`; `undefinedRepositoryFilterRefusesInsteadOfCommittingRaw` |
| `S` is stale after the repository's format changed | `objectFormatOrRefStorageChangeRebuildsProfile`; `unknownExtensionMakesProfileUnavailable` |
| a link in `S` replaced by a file | `shallowWritingFlagsRefusedInProfile`; `replacedLinkRebuildsProfile` |
| two calls build `S` at once | `concurrentBuildsYieldOneDirectory` (R1) |
| the agent's concurrent git sees a different locking | `heldRefLockFailsLikePlainGit`; `heldIndexLockFailsLikePlainGit` |
| a repository program runs anyway | `profileRunsNoRepositoryProgramForAnyVerb` (every profiled verb the app uses, with the hostile repository above; with the decoy keys on a git of 2.55 or later when the test machine has one) |
| a branch checked out in the main worktree is moved or deleted from a linked worktree, or the reverse | `branchGuardsMatchPlainGitFromBothWorktreeKinds` (third review; the 15 operations of the first critic's M1) |
| a branch rename replaces the `S/HEAD` link | `branchRenameRefusedInProfile` |
| a link among the common directory's children sends writes outside the repository | `childLinkOfCommonDirRefused` (B); `pruneNeverFollowsALinkedWorktreesDirectory` (R6; SDK copy in R8) |
| the fix-up or the relocator writes a `.git` outside the path the app passed | `fixUpOnlyTouchesThePathItPassed`, `fixUpRefusesALinkedParent` (R6); `relocatorRepairNeverWritesOutsideRecordedWorktrees` (R7) |
| the replay writes through a linked `config`, or after a failed identity check | `replayNeverWritesThroughALinkedConfig`, `replaySkippedWhenIdentityCheckFailed` (R6) |
| a remote rename drops the user's uncarried keys | `remoteRenameKeepsUncarriedKeys` (R6) |
| a carried value injects a key into `S/config` | `valueWithNewlineCannotInjectKey`, `builtConfigRoundTripsExactly` (R1) |
| the required marker breaks a read | `requiredMarkerOnlyOnStagingVerbs` (C, pure); `requiredMarkerNeverReachesReads` (real git: `status`, the turn-end diffs and the lock reconcile on a stat-dirty filtered file succeed and count raw content; R4) |
| a file the user ignores through the repository's `core.excludesFile` is committed | `repositoryExcludesFileOutsideRepositoryIsCopiedOrRefused` (R1); `excludesFileCopyMatchesPlainGit` (R4) |
| a `relativeWorktrees` repository loses every app call | `relativeWorktreesRepositoryKeepsTheProfile` (R4) |
| an inert query contacts the network | `inertQueryNeverFetches` (R4: a partial clone with a missing commit and a local HTTP listener; the path-form queries send nothing, and a `rev-parse HEAD^{commit}` runs in the profile) |
| a partial clone's write fails half-way | `partialCloneLazyFetchThroughProfileMatchesPlainGit` (R4, a reachable promisor over the test override); `partialCloneWriteRefusedUpFrontOnlyWhenFetchCannotMatchPlainGit` (R2) |
| a refresh replaces `S/config` under a running write, or two builders collide | `refreshNeverReplacesConfigUnderARunningWrite`, `twoProcessesBuildingOneProfileShareIt` (R1) |
| a replay is lost to a crash | `replayCompletesAfterCrash` (R6) |
| one worktree's own keys (`config.worktree`) reach another worktree's calls (step 0b) | `sparseLinkedWorktreeMergeStaysInsideCone` (R4, real git: the fixture of 3.12.2, `merge other` in the sparse linked worktree through the profile writes nothing outside `a/` while the main checkout is full), `perWorktreeIdentityStaysInItsWorktree` (R4), `profilePerGitDirectoryNamesAndLinks` and `worktreeConfigCarriedOnlyWithTheExtension` (R1), `configWriteFromLinkedWorktreeMatchesPlainGit` (R4: `push -u` and `branch --track` from a linked worktree whose `config.worktree` sets the same key) |
| an `S` outlives its worktree or is reused for a new one of the same name (step 0b) | `profileRemovedWithItsAdminDirectory` and `sweepRemovesProfilesOfVanishedWorktrees` (R6, R1); `recreatedAdminDirectoryRebuildsItsProfile` (R1) |
| a valueless key flips to `false` (step 0b) | `valuelessEntryWrittenAsBareName`, `listingKeepsValuelessDistinctFromEmpty` (R1); `valuelessKeyStaysValueless` (R4) |
| a bare location runs as a non-bare repository (step 0b) | `bareLocationConfigSaysBare` (R1); `bareLocationProfileStaysBare` (R4: `rev-parse --is-bare-repository` is `true`, `rev-parse --verify` answers, `fetch <src> main:main` succeeds as in plain git) |
| a pathspec commit with nothing to commit starts the submodule child (step 0b) | `pathspecCommitWithNothingToCommitNeverStartsSubmoduleChild`, `commitGetsAllowEmptyOnlyAfterPrecheck` (R2) |
| `worktree remove`'s child reads the wrong keys or a submodule's own config (step 0b) | `worktreeRemoveWithoutForceRefusedInProfile` (R2), `removalProbesThenForcesAndNeverStartsGitsCheck` (R7), `worktreeRemoveRunsWithForceOnly` (R4) |
| a key that changes an honest result is dropped (step 0b) | `honestResultKeysMatchPlainGit` (R4: `attr.tree`, `branch.<b>.description` with `merge.branchdesc`, `core.useReplaceRefs=false` with a replacement ref, `add.ignoreErrors`, `merge.renormalize`, `submodule.active`); `matcherFollowsGitCaseRules` and `sectionWidePatternsMatchEveryKeyOfTheSection` (R6) |
| other honest kinds | in `writeProfileMatchesPlainGitAcrossRepositoryKinds`, added by the third review (the first critic's S8): a submodule with a moved and a dirty gitlink, `index.sparse=true`, `core.sharedRepository=group`, rerere replaying a recorded resolution through the `rr-cache` link, the excludes-file copy, `extensions.relativeWorktrees`; and the kinds of the first critic's matrix above |

#### 3.12.6 Cost

Per call: an environment built in memory; about five `stat` calls (the two config files, `info/exclude`, the two copied files when
present) and an `lstat` of `S`'s links; only when those changed, one copy and one `git config` spawn (8 to 11 ms to build `S`, V,
step 0). Step 0 measured the six turn-end commands at 10,000 and 100,000 files with and without the profile on 2.39.5 and 2.56.1:
no difference beyond noise (V, Linux). Writes add the replay's two listings of `S/config` (a few kilobytes, in memory) for every
profiled call, and one `git config --file` spawn per changed key only when a command changed config; the fix-up runs only after
`worktree` subcommands. The third review adds twelve `lstat` calls per call (step 5a), one `diff --cached --quiet` before a `commit`
that names no pathspec, and for a config-writing call one copy and one rename of `<C>/config`. Step 0b adds one `S` per git
directory (a few kilobytes of files and nine links each, built once per worktree, 8 to 11 ms), two `stat` calls per call (the
admin directory and its `config.worktree`), a listing of `<C>/worktrees` at each build or refresh (the sweep), and for nvrsion's
per-edit commit one `diff --quiet HEAD -- <paths>` (in batches) before the commit. The cost of `core.fsmonitor=false`
on a large macOS repository stays U (drill O12).

#### 3.12.7 The SDK's profile (part R8)

The SDK runner gets the same profile from its own copy (`package`, in a new file), because the app cannot hand it the app's
declarations (H3-D1). It builds `S` with the same layout (from step 0b one `S` per git directory, `<root>/<16 hex of C>/main` or
`/wt-<16 hex of the admin directory's name>`, the name taken from the `<C>/worktrees` listing by identity as in the app (H3-D98;
`HostGitSDKProfile.profilePath` for the arithmetic and `listedAdminDirectoryName` for the name, 4.2, H3-D104), with the same
`config.worktree-carried` include, the same lifecycle and sweep, and its own `HostGitSDKWorktreeAdmin` removing the `S` of an admin
directory it removes), the same carried, never-carried and user-files-only lists and matcher (H3-D114), valueless entries and `core.bare` written as the app writes them, the required filter names for row g, the
config replay and the pointer fix-up (the SDK's `worktree add` in lanes, transfers and restores, and its `remote add origin` in
materialisation, need both). Differences: no e7 exemption and no user programs (as today, 4.3); the user's system and global data
keys are read with `git config --show-scope --list --includes` and filtered to the carried list, which needs no provenance rule
because only data is carried; and the **root** under which it builds `S`:
- in the app, `<dataRoot>/host-git/sdk`, handed over through the existing public `searchEnvironmentAugmenter`: the app's closure at
  `AppStore.swift:4447` adds `HYDRANGEA_HOSTGIT_PROFILE_ROOT=<root>` to the search environment it returns (part J's line), and the
  SDK reads that key only from the augmenter's output, never from the process or the call's environment. When the app finds the data
  root inside an agent-writable root it sets the key empty, and the SDK refuses profiled calls (no new `public` declaration; H3-D64);
- without an augmenter (`hydrangead`, the SDK's own tests), `<NSTemporaryDirectory()>/hydrangea-host-git-<uid>`, created mode 0700 and
  refused when its owner is not the process's user. On a node, the daemon runs no host git where a session is mounted (10.9).

**Who writes the SDK's after-steps** (third review, the second critic's should-change). R8 writes the SDK's profile file: the builder,
the key lists, the pure replay and fix-up, the descriptor writes (`HostGitSDKProfile.applyReplay`, `fixUpWorktree`) and the
SDK's `HostGitSDKWorktreeAdmin` (prune and admin-directory removal through descriptors). E writes the calls in the SDK
`GitRunner.swift` region it owns: before the spawn, in each of the three spawn paths, an `lstat` of the common directory `C` (without
following a link) that gives its `(device, inode)`, kept as `commonIdentity`; after the child exits, the before- and after-listing
of `S/config`, the replay (passing `commonIdentity`), the fix-up after `worktree add|move`, the link check, and from step 0b the
removal of a git directory's `S` after a successful `worktree remove --force` (one call, no size; the name taken before the spawn
with `listedAdminDirectoryName`, as the app's runner does), all by calling R8's declarations; and step 5a in `HostGitHardening.location(cwd:args:)`. The SDK runner has **no after-call identity check** (4.3), so
the replay's own checks (the descriptor of `C`, opened with `O_DIRECTORY | O_NOFOLLOW` before anything is installed, compared with
`commonIdentity`, the `lstat` taken before the spawn; the `config.lock` protocol; `O_NOFOLLOW` reads) and the fix-up's (the
link-free walk and `O_NOFOLLOW` descriptors of the path it passed) are its only guard against a swap during an SDK call; they hold
without the identity check, because every write is relative to a descriptor whose identity was compared, and a swap then only makes
the replay or fix-up give up and log. **What the SDK still lacks compared with the app:** the app's after-call identity check
(3.5.4) compares `C`, `T`, `W` and four of `C`'s children and quarantines the repository when it fails; the SDK has no quarantine,
so a mismatch of `commonIdentity` there only means that the replay is not installed and one line is logged (LOG18
`replay=lost`), and the SDK compares nothing else about those directories after the call. The SDK has no journal of pending replays: a lost SDK replay (materialisation's
`remote add origin`) fails the materialisation through its existing error path, which retries the whole materialisation.

A profiled SDK call whose profile cannot be built throws `HostGitSDKRefusal.profileUnavailable`; snapshots, restores, transfers,
convergence and materialisation then fail through their existing error paths and are logged, and nothing runs unprotected. Two SDK
tests use a repository-local clean filter on purpose (`HydrangeaSnapshotRestoreTests` at 4628, `HydrangeaServiceTests`'
`installUnstableWorkingTree` at 1525); a `DEBUG` task-local `HostGitHardening.$testCarriesRepositoryFilters` (seam T6, 5.3) carries
the repository's filter definitions into `S` for them.

#### 3.12.8 What it cannot cover

- What git reads through the admin directory and the `commondir` file: the ref redirection and the directory swaps of 3.5.4 (data,
  detected; G3), and the work tree renamed and replaced by a link (confidentiality, detected for app calls; G5).
- What git reads from the work tree: `.gitattributes` (only the user's own global drivers can be selected, open point 10.11),
  `.gitmodules` (chain 23's per-name override, closed for `commit` and `stash push` by 3.12.4, and for `worktree remove` by its
  `--force` form), `.lfsconfig` (git-lfs's own rules), `.mailmap` (data).
- A future git that reads a new program-naming file from the admin directory or the common directory; the release that raises the
  ceiling re-reads git's documentation for files read from `GIT_DIR` and `GIT_COMMON_DIR` (open point 10.3).
- The inert queries read repository config in the plain location; they run nothing on any version this plan checked (3.3), and step
  0b read their source at v2.39.5 and v2.56.0 and found no run-command, hook or index write (S0-11). From the third review they read no object either (only `rev-parse`'s path and flag forms stay
  inert) and get `GIT_NO_LAZY_FETCH=1`, so none can start a partial clone's fetch that would read the repository's URL-scoped
  `http.*` keys. In the plain location they still follow `include.path`, so a FIFO there stalls them until the runner's timeout
  (a denial of service, the second critic's note).
- A swap of a common directory's child during a call (step 5a sees only what was there before): 3.5.4's detection, then quarantine.
- F3: the user's own tools still read the repository's config.

**With landing 1, and instead of landing 2.** The profile replaces landing 2's check for every call, without a race (3.9). What
stays for landing 2 is the Hydrangea data-source gate for quarantined repositories (part N).

### 3.13 Log lines

Logger subsystem `com.nucleic`, category `hostgit`; watched during the soak. `repo=` is the first 8 hex digits of SHA-256 of the
canonical common directory; no paths, no values, no key subsections that 3.10 redacts. Every app-side line is written through
`HostGitNotices.log(_:dedupeKey:)` (H3-D123); a line the table calls deduplicated passes the key `<h8>|<reason>` (`<h8>` is the
`repo=` value, `<reason>` the line's `reason=` code; LOG4 uses its `reasons=` codes joined by `,`), the rest pass `nil`. Two rows need
another key: LOG15 (once per verb per run) passes `version|<verb>` and is written once per verb per 10 minutes, since `dedupeInterval`
is the only interval; LOG17 (sampled once per repository per hour) passes `<h8>|staged` and is likewise written at most once per
10 minutes, a denser sample of an info line.

| # | Line | Level | When |
|---|---|---|---|
| LOG1 | `hostgit.executable runner=<app\|sdk> kind=<apple\|homebrew\|other> version=<x.y.z\|unknown> ceiling=<within\|above> hooks=<none\|per-name\|pinned>` (the raw values of `HostGitHookPolicy`; nothing is refused by version, H3-D54) | info | a new executable identity |
| LOG2 | `hostgit.location.refused repo=<h8> verb=<verb> reason=<code>` | notice | the location rule refused (codes include `link-below-root`, now also for a link among the common directory's children, 3.5.1 step 5a; `walk-above-root`, `quarantined`); the profile refused a verb (`profile-verb`), a partial clone's work-tree write (`partial-clone`), a staging verb for an outside excludes file (`excludes-outside`), or a `stash push` with a gitlink (`stash-gitlink`); or the trust snapshot left a project out (`verb=snapshot reason=root-is-link`); once per repository and reason per 10 minutes |
| LOG3 | `hostgit.location.changed repo=<h8> verb=<verb> what=<commondir\|common-identity\|admin-identity\|worktree-identity>` | error | the identities changed during a hook-firing call (3.5.4), or the work tree's identity changed between `add` and `commit` in parts H and K0 (`verb=commit`) |
| LOG4 | `hostgit.config.refused repo=<h8> verb=<verb> reasons=<codes> keys=<redacted names>` | notice | landing 2 refusal; once per repository and verdict per 10 minutes |
| LOG5 | `hostgit.config.tamper repo=<h8> verb=<verb> files=<config\|config.worktree\|include:<n>>` | error | stamps changed during a checked call |
| LOG6 | `hostgit.quarantine repo=<h8> cause=<location\|stamps>` | fault | a repository quarantined until the app restarts (landing 1 onward; owner answer d) |
| LOG7 | `hostgit.transport.refused repo=<h8> verb=<verb> reason=local-remote` | notice | git reported `transport 'file' not allowed` |
| LOG8 | `hostgit.lfs.push repo=<h8> ok=<bool> exit=<code> profile=<repository\|app-owned>` | info | the LFS step before a push |
| LOG9 | `hostgit.lfs.missing repo=<h8> reason=<missing\|endpoint>` | notice | an LFS push with no git-lfs found, or (third review) with an LFS endpoint that is not `https`, `ssh` or `http` (3.11) |
| LOG10 | `hostgit.mount.refused session=<short> reason=<code>` | notice | a scratch container refused |
| LOG11 | `hostgit.mount.ok session=<short> roots=<n>` | info | scratch mounts selected |
| LOG12 | `hostgit.userPrograms repo=<h8> helpers=<n> ssh=<managed\|env\|global\|default> gpg=<n> lfs=<user\|local\|none> truncated=<bool> dropped=<n>` | info | snapshot refresh (`dropped` counts entries from agent-writable files) |
| LOG13 | `hostgit.read.profile repo=<h8> event=<built\|refreshed\|joined\|fallback\|swept> reason=<code> dropped=<n>` (`joined`: another builder's `S` was validated and used; reasons include `unwritable-entry` and `excludes-outside`; `swept`: the launch sweep, once per launch, with `repo=-` and `dropped=` the number of folders removed, H3-D106) | info (`fallback`: notice) | the app-owned directory built, refreshed, or not usable (then the call is refused, M11); `dropped` counts repository keys not on the carried list, never their names |
| LOG18 | `hostgit.profile.after repo=<h8> verb=<verb> replayed=<n> replay=<ok\|lost\|journaled\|none> fixedPointers=<n> links=<ok\|rebuilt> head=<ok\|replaced> pruned=<n>` | info (`lost`, `head=replaced`: notice) | the config replay copied `n` keys into the repository's config, or gave up (`lost`: the identity check failed, `config.lock` was held, or `config` was not a regular file), the pointer fix-up rewrote `n` `.git` files, a link in `S` was found replaced and `S` rebuilt, or `HostGitWorktreeAdmin` removed `n` admin directories (3.12.4) |
| LOG14 | `hostgit.capture.gated kind=<session\|project\|convergence> repo=<h8>` | info | the Hydrangea data-source gate dropped an item |
| LOG15 | `hostgit.version.refused verb=<verb> version=<2.54.n\|unknown>` | notice | alternative b of question h only (nothing is refused by version otherwise); once per verb per run |
| LOG16 | `hostgit.index.refused repo=<h8> reason=<entry-name\|split-index\|extension\|format\|size\|locked>` | notice | part K0 refused to stage (3.14); once per repository and reason per 10 minutes; never the entry's name |
| LOG17 | `hostgit.index.staged repo=<h8> entries=<n> bytes=<n> ms=<n> dropped=<extension codes>` | info | part K0 staged through a checked copy; sampled once per repository per hour in the soak |

### 3.14 Staging through a checked copy of the index (part K0)

**The problem (chain 22; second critic, M4, V on 2.39.5 and 2.47.3).** git does not check the names in an index when it loads it.
It checks a name only when it adds the entry, after it has already hashed the file into objects. An index entry named `../secret/id_key`
in the agent-writable index makes `add -A` read that file outside the work tree, write its blob into `<C>/objects` (which the agent
can read) and exit 0; `commit` records it, and autoship pushes it to a remote the agent chose. No pin, flag or config check touches
the index. git already refuses such a name when it reads a tree (`read-tree`, V), and treats an entry below a link inside the work tree
as deleted (an entry `link/secret` with `link` pointing outside the work tree was not hashed, V on 2.47.3), so the one gap is a name that
climbs out of the work tree.

**Which calls.** Every app commit path that runs `add` against the real, agent-writable index:
- ship and autoship: `WorktreeManager.finalize(_:commit:onCommit:)` with `.auto` and `finalizeForShip`, which run
  `GeneratedOutputGuard.stageAll` (through the SDK runner), then `rm --cached`, `diff --cached` and `commit` (through the app runner);
- `NvrsionTrunk.recover`'s unscoped `add -A` and its commit;
- `NvrsionTrunk.land`'s per-edit `add -A -- <specs>` and commit. The second critic judged it safe because its pathspecs are limited,
  but a pathspec matches an index entry by prefix at a `/` boundary, so a spec `a/foo` (a path the agent edited and then made a
  directory) matches an entry `a/foo/../../<outside path>`; it is covered too.

Snapshots are not: their scratch index is app-owned and seeded from a tree (`HydrangeaSnapshotter.swift:594-597`), and `read-tree`
refuses such names.

**The procedure** (`HostGitStaging.withCheckedIndex`, new file `Sources/NucleicCore/Git/HostGitIndexGuard.swift`):
1. Resolve the location as the runner does (3.5.1); it must pass. Take the work tree's identity
   (`HostGitLocationIdentity.workTreeIdentity`, an `lstat`).
2. Open `GIT_DIR` by descriptor, `HostGitDescriptorFiles.openDirectory(_:expected:)` with the identity step 1's location gave it
   (`HostGitLocationIdentity.admin` for a linked worktree, `.common` for a main checkout), so that a `GIT_DIR` renamed and replaced by
   a link before this step refuses instead of redirecting the writes below (dispatch check, H3-D113: every write the app makes into
   an agent-writable git directory goes through a descriptor, 3.12.4). Take git's own lock relative to it:
   `HostGitDescriptorFiles.lock(named: "index", in:, retryFor: 2)` (`openat` of `index.lock` with `O_CREAT | O_EXCL | O_NOFOLLOW`,
   retried every 50 ms for up to two seconds: a turn-end porcelain `diff` holds it for a moment while it refreshes the index, chain
   25), then fail as git's own would ("index.lock exists"; LOG16 `locked`). Holding it keeps the agent's honest git from writing the index
   while the app stages; an agent that ignores the lock changes only what the app overwrites at step 6.
3. Read `index` relative to that descriptor with `HostGitDescriptorFiles.readRegularFile(named:in:limit:)` at 512 MiB (it refuses a
   link, a FIFO, a directory or an oversize file without blocking; LOG16 `size`). A missing index is an empty one.
4. Parse and check it in memory (`GitIndexFile.checked`, below). A refusal refuses the whole call before git runs (LOG16, notice M10).
   The checked bytes, rewritten as below, are written to an app-owned copy `<NucleicPaths.dataRoot>/host-git/index/<UUID>` (directory
   mode 0700, file 0600, `SessionFileOpen.writeNewFile`). The data root is outside every container mount; until H2's mount guard
   exists, the part checks that the copy's directory is not inside an agent-writable root and otherwise refuses, as option R does.
5. Run the body (the staging and the commit) with the caller environment `GIT_INDEX_FILE=<copy>`, which the runners keep (3.6.4),
   so **git reads exactly the bytes the app checked**: there is no window. git rewrites the copy itself (through `<copy>.lock`). Between
   the `add` and the `commit` the work tree's identity is compared with step 1's (second critic, M3); a change skips the commit, logs
   LOG3 `what=worktree-identity`, posts M5 and quarantines the repository (3.10).
6. On success, write the copy's final bytes into the held `index.lock`, `fsync` it and rename it onto `index`, both relative to the
   descriptor of step 2 (`HostGitDescriptorFiles.commitLock(named: "index", in:, lockDescriptor:, contents:)`), which is what git
   itself does, and which works when the data root and the repository are on different volumes. On any failure,
   `HostGitDescriptorFiles.abandonLock` and remove the copy; the real index is untouched. The descriptor is closed at the end.

**What is checked in the index, and how its format is read** (`GitIndexFile`, pure Swift over `[UInt8]`, no git process; git's
`Documentation/gitformat-index.adoc` at v2.56.0). **The order of the parse** (step 0's item 5): in a split index the main file's
entries are replacement and deletion records, with empty names and not sorted, so a parser that checks names and order before it
reads the extensions refuses with `format` and never sees `link`, and M10's split-index variant and LOG16 `split-index` never
appear (V, step 0). The parse therefore runs in two passes. Pass 1 checks the header and the trailer length, walks the entries
structurally only (each entry's length, from the version's name encoding, tolerating empty names), and reads the extension
signatures that follow (or jumps there through `EOIE` when present); a `link` extension refuses at once with `split-index`, and an
unknown required extension with `extension`. Pass 2 applies every check below to the entries. Test `refusesSplitIndex` uses an index
written by real git after `git update-index --split-index` with a modified entry, not a synthetic one, and expects `split-index`.
- **Header:** the signature `DIRC`, version 2, 3 or 4, and the entry count. Anything else refuses (`format`).
- **Entries:** each has a fixed part (ctime, mtime, dev, ino, mode, uid, gid, size: 40 bytes; the object id, 20 bytes for SHA-1 or 32
  for SHA-256; the 16-bit flags), then 16 bits of extended flags when the version is 3 or 4 and the extended bit is set, then the
  name: in versions 2 and 3 NUL-terminated and padded with NULs to a multiple of 8 bytes from the entry's start; in version 4 a
  varint (the number of bytes to drop from the previous name) and a NUL-terminated suffix, unpadded. The 12-bit length in the
  flags must match the name (or be `0xFFF` for a longer one). Entries must be sorted by name and stage, as git writes them. The object
  format, which fixes the id length, comes from `git rev-parse --show-object-format` run once per common directory through the runner
  (a read verb). A truncated or inconsistent file refuses (`format`).
- **Names:** refused under git's `verify_path` rules with both `core.protectHFS` and `core.protectNTFS` on, whatever the repository
  says (stricter than git on Linux, never looser): an empty name or component, a leading `/`, a trailing `/` (except on a sparse
  directory entry), a component `.` or `..`, a component that is `.git` in any case or in a spelling HFS+ or NTFS treat as `.git`
  (`.git` followed by spaces or dots, HFS-ignorable code points, `git~1`, `.git::$INDEX_ALLOCATION`), a backslash, and `.gitmodules`
  as a link. One refused name refuses the call (`entry-name`); the name is never logged or shown.
- **Modes:** `100644`, `100755`, `120000`, `160000`, and `040000` only for a sparse directory entry.
- **Extensions** (a 4-byte signature and a 4-byte size each). A signature whose first letter is lowercase is required, and git
  refuses one it does not know. `sdir` (sparse index) is kept, and its directory entries are checked like any name with the trailing
  `/` removed. `link` (split index) refuses the call (`split-index`): the shared part lives in a second file under `GIT_DIR`, which
  git would read without the check. Any other required extension refuses (`extension`). Every optional extension is **dropped** from the
  copy: `TREE` (the cache tree; `commit` rebuilds it), `REUC` (resolve-undo), `UNTR` (the untracked cache, which lists untracked names
  that `add -A` would trust without reading their directory, so a crafted one could feed names nobody checked), `FSMN` (fsmonitor is
  pinned off), `EOIE` and `IEOT` (offsets that dropping invalidates). The trailing hash is then recomputed over the rewritten bytes
  (`Insecure.SHA1` or `SHA256` from CryptoKit, or swift-crypto on Linux, as `SessionStorageArchiver.swift` already imports them); an
  all-zero trailer (`index.skipHash`) is accepted on input and replaced by a real hash, which git 2.39 requires.

**What honest users see.** Nothing, except: a repository with `core.splitIndex=true` cannot be shipped or autoshipped from Nucleic
and its nvrsion edits do not land (M10 says to run `git update-index --no-split-index`; split indexes are rare, and
`feature.manyFiles` does not turn them on). The untracked cache and the cache tree are not used for the app's own staging and are
rebuilt by git afterwards.

**Cost on a large repository.** An index for 100,000 files is about 8 to 12 MB in versions 2 and 3, less in version 4. Per call: one
read, a linear parse, one SHA-1 over the file (roughly 20 ms on Apple silicon), one write of the copy, and after the commit one more
read, write, `fsync` and rename; estimated 50 to 100 ms in all. For ship and autoship that is once per ship. For nvrsion it is once per
edit landed on the trunk, which is the case to watch; and without the untracked cache, `add -A` scans for untracked files itself, which
costs more in a repository with many directories (nvrsion's pathspec-limited add scans only the edited paths). U until drill O12
measures K0 on the owner's largest repository; LOG17 records the time in the soak.

**Where it belongs: landing 1** (H3-D35). It closes a no-user-action read of any file the user can read and its push to a remote the
agent chose, through autoship, without any race, and it needs nothing from H2 or landing 2. No later stage closes it otherwise: G3
leaves the index writable in every route, because the agent's own `git add` needs it. Owner answer f (2026-11-16): yes, in
landing 1.

## 4. Frozen interfaces

Freeze before dispatch. Bodies are elided; a `{ get }` or `{ get set }` marks a computed property (over lock-protected storage
where it is static and mutable: both packages build in the Swift 6 language mode). Each declaration compiles as written once its
body is supplied, against `005d82678` (H1-0 committed; re-checked 2026-11-16: the declarations H3 consumes from H1-0,
`SessionFileOpen.readRegularFile(_:limit:)`, `createExclusive(_:mode:)`, `writeNewFile(_:contents:mode:)`,
`replaceEntry(from:to:)` and `SessionFileOpen.Identity`, are in `SessionFileOpen.swift` as this plan uses them; re-checked at
`f21ac7ec7` by this revision, where no source file changed after `005d82678`; the new declarations of this revision use only
Foundation, `Project`, `SessionFileOpen` and types declared in this section; the third review's additions likewise, with
`SessionFileOpen.Identity` and `SessionFileOpen.Failure` as they are in the working tree, and the working tree's uncommitted change
to `SessionFileOpen.swift` touches neither). Section 5.9 says
in which order the parts write them.

**The freeze writes this section as code** (dispatch check, H3-D102). In wave 0 of 5.9 one worker writes every **new** declaration
of this section (new types, new functions, new extensions, the landing-2 block excepted) into the file this section names for it, on
both sides, as compiling code: each function, computed property and initializer gets the body `fatalError("H3 part <X>: not yet
written")`, naming the part that fills it; a stored `static let` whose value this section gives (`maxPrefixCount = 384`,
`hookEvents`, `pointerReadLimit = 4096`, `ceiling`, `readLimit`, `rootEnvironmentKey`, …) is written with that value, and one whose
value it does not give (`inertQueryVerbs`, `carried`, `shallowWritingFlags`, …) as `static let x: T = { fatalError("H3 part <X>: not
yet written") }()`, which compiles and traps only when first read; stored properties of structs, enum cases and `@TaskLocal`
defaults are written as declared. Changes to **existing** declarations (`GitRunner.maxArguments`, `pointAtExecutable`,
`handleLinuxContainerCall`'s two parameters, the deleted `GitDirResolver` functions) stay with the parts that make them. Nothing new
is `public` in the hydrangea package. Both packages compile on the Mac with the stubs, and the stubs are committed as their own
commit before wave 1. A part then replaces the stubs it owns with bodies and changes no frozen signature without the supervisor; no
stub remains when it reports done. In the region tables of 5.3 and 5.4, "new file" for a file this section names means the file
wave 0 created: the part writes its bodies and does not declare its types again. A part may add `private` or `fileprivate` helpers
(stored properties, types, functions) in the files it owns; the only other new declarations a part writes are the ones its region
names outside this section (part H's `trailerParagraph`, part E's `package` version cache and its four test-target traits); any other
new internal or `package` declaration goes through the supervisor (check of the dispatch check's revision).

Every new app declaration is internal to `NucleicCore`; every new SDK
declaration is `package`. **No `public` declaration is added to the hydrangea package**; one optional `public` seam is listed as
PROPOSED in 4.2 and is not built. In `NucleicCore`, the public `GitDirResolver.commonDir(forWorktree:)` and
`commonDirMount(forWorktree:readOnly:)` are deleted (their only callers are changed by part G; `NucleicApp` does not use them).

### 4.1 The app (`NucleicCore`, internal)

**`Sources/NucleicCore/Git/HostGitTypes.swift` (new, part A).** Every value type the other parts share, so that parts B to J
compile against one file written first.

```swift
import Foundation

/// Section 3.3.
enum HostGitVerbClass: String, Sendable, Equatable, CaseIterable {
    case read
    case hookFiring = "hook-firing"
    case network
}

/// A git release, from `git version` (section 3.4).
struct HostGitVersion: Sendable, Equatable, Comparable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    static let configHooksIntroduced = HostGitVersion(major: 2, minor: 54, patch: 0)
    static let eventSwitchIntroduced = HostGitVersion(major: 2, minor: 55, patch: 0)
    /// The newest release this plan was checked against; any 2.56.x is at or below it.
    static let ceiling = HostGitVersion(major: 2, minor: 56, patch: Int.max)

    /// "git version 2.39.5 (Apple Git-154)", "git version 2.47.1.windows.1", … Nil when unparseable.
    static func parse(_ versionOutput: String) -> HostGitVersion?
    static func < (lhs: HostGitVersion, rhs: HostGitVersion) -> Bool
    var description: String { get }
}

/// What the running git's version means for pin row b (section 3.4). Nothing is refused by version (H3-D54);
/// the value decides only whether row b is emitted and what LOG1's `hooks=` field says.
enum HostGitHookPolicy: String, Sendable, Equatable, CaseIterable {
    case none                                   // up to 2.53.x: no configured hooks exist
    case perNameOnly = "per-name"               // 2.54.x: no event switch exists; row b is not emitted
    case pinEventSwitches = "pinned"            // 2.55 and later, and unknown (nil): row b is emitted
    static func forVersion(_ version: HostGitVersion?) -> HostGitHookPolicy
}

/// Section 3.1 step 2 (H3-D58). Decided from the resolved file name: `git`/`git.exe`, `gh`/`gh.exe`, anything else.
enum HostGitExecutableKind: String, Sendable, Equatable, CaseIterable {
    case git
    case gh
    case passThrough = "pass-through"
    static func of(resolvedPath: String) -> HostGitExecutableKind
}

/// Section 3.3: where a git call runs (H3-D55).
enum HostGitProfileKind: String, Sendable, Equatable, CaseIterable {
    case inertQuery = "inert"        // the plain location of 3.5
    case noLocation = "none"         // no repository; the app-owned global file
    case appOwned = "app-owned"      // the app-owned profile of 3.12
}

/// Why the app-owned profile could not be built or used (section 3.12.2; message M11, LOG13 `reason=`).
enum HostGitProfileFailure: String, Error, Sendable, Equatable, CaseIterable {
    case dataRootExposed = "data-root"
    case unreadableConfig = "unreadable-config"
    case unknownExtension = "unknown-extension"
    case buildFailed = "build-failed"
    /// Third review: an entry `S/config` or `S/global` cannot hold safely, or the read-back differed (3.12.2).
    case unwritableEntry = "unwritable-entry"
    /// Third review: the repository's own excludes or attributes file lies in another agent-writable folder; only the
    /// staging verbs are refused (M11b, 3.12.2).
    case excludesOutsideRepository = "excludes-outside"
    /// More than 16 repository filter names for row g of 3.6.1.
    case tooManyFilters = "too-many-filters"
}

/// A resolved git (or gh, or git-lfs) program.
struct HostGitExecutable: Sendable, Equatable {
    /// Absolute and `realpath`-resolved; outside every agent-writable root.
    let path: String
    /// Nil for gh and git-lfs, and for a git whose version could not be parsed.
    let version: HostGitVersion?
    var isAboveCeiling: Bool { get }
    var hookPolicy: HostGitHookPolicy { get }
}

/// Section 3.2. Built from the app's records only.
struct HostGitTrustSnapshot: Sendable, Equatable {
    /// `<bounded-canonical project.rootPath>/.git` for every known project (section 3.2).
    let recordedCommonDirectories: Set<String>
    /// Canonical; the control base, the sessions root, and each sandboxed project's root and worktree base.
    let agentWritableRoots: [String]
    /// Owner answer e7 (section 3.6.6): recorded common directories whose every project has `sandbox == nil`, is not
    /// Nucleic Control, and whose root lies outside every agent-writable root. A subset of `recordedCommonDirectories`.
    let exemptCommonDirectories: Set<String>

    /// Resolves project paths with the bounded resolution of 3.5.1 step 3 (links followed only above an
    /// enclosing agent-writable root); a project with a link below one is left out of all three sets.
    static func make(projects: [Project], controlBase: String, sessionsRoot: String) -> HostGitTrustSnapshot
    /// The control base and the sessions root only: the state before the first publish. No exempt directories.
    static func initial(controlBase: String, sessionsRoot: String) -> HostGitTrustSnapshot
    /// Recomputes all three sets over the union of the snapshot's projects and `projects`.
    func merging(projects: [Project]) -> HostGitTrustSnapshot
    /// Whole components; `path` canonical.
    func isInsideAgentWritableRoot(_ path: String) -> Bool
    /// True when `path` lies strictly inside an agent-writable root other than itself (section 3.8 step 4).
    func isNestedInAnotherRoot(_ path: String) -> Bool
    /// `exemptCommonDirectories.contains(commonDirectory)` (section 3.6.6).
    func keepsRepositoryPrograms(commonDirectory: String) -> Bool
}

/// Where host git looks (section 3.5). Paths canonical.
struct HostGitLocation: Sendable, Equatable {
    let workTree: String?          // nil for a bare repository
    let gitDirectory: String       // the admin directory T, or C for a main checkout
    let commonDirectory: String    // C
    let isLinkedWorktree: Bool
}

enum HostGitLocationRefusal: String, Error, Sendable, Equatable, CaseIterable {
    case pointerMismatch = "the worktree's git pointer does not name the project's own git folder"
    case gitEntryNotRegular = "the worktree's .git is neither a regular file nor a folder"
    case noRepository = "no repository was found where one is expected"
    case unsupportedLayout = "the project folder is a linked worktree or a submodule checkout"
    /// Third review (3.5.1 step 5a): a child of the common directory is a link or of the wrong kind.
    case linkBelowRoot = "an entry inside the repository's git folder is a link"
}

/// Device and inode of C, T and W, taken at the check (section 3.5.4).
struct HostGitLocationIdentity: Sendable, Equatable {
    let common: SessionFileOpen.Identity
    let admin: SessionFileOpen.Identity?
    /// `<T>/commondir`'s content as read at the check; nil for a main checkout.
    let commondirContent: String?
    /// The work tree's own entry, by `lstat` (a link has an identity of its own); nil for a bare repository.
    let workTree: SessionFileOpen.Identity?
    /// Third review (3.5.1 step 5a): `objects`, `refs`, `logs` and `worktrees` under C, by `lstat`, keyed by name;
    /// an absent child has no key.
    let commonChildren: [String: SessionFileOpen.Identity]

    /// `lstat` of `path`; nil when it is missing. Used by the after-call check and by parts H and K0.
    static func workTreeIdentity(_ path: String) -> SessionFileOpen.Identity?
}

enum HostGitLocationChange: String, Sendable, Equatable, CaseIterable {
    case commondir
    case commonIdentity = "common-identity"
    case adminIdentity = "admin-identity"
    case workTreeIdentity = "worktree-identity"
    case commonChildIdentity = "child-identity"   // third review, step 5a
}

/// The app-owned profile's location (section 3.12; parts R1, R2, R5, R6). The name is kept from option R, which used it
/// for reads only; it now serves every profiled call. Declared here so that parts D, I, R1 and R6 share one type.
/// Step 0b: one per git directory (3.12.2), so `commonDirectory` is `P/main` or `P/wt-<16 hex>` (H3-D87).
struct HostGitReadLocation: Sendable, Equatable {
    let commonDirectory: String     // S of the location's git directory
    let globalConfigPath: String    // S/global
    /// Third review: the repository's filter names for row g of 3.6.1 (at most 16), passed only to staging verbs.
    let requiredFilters: [String]
    /// Third review: the carried `extensions.partialclone` is set (3.12.4).
    let isPartialClone: Bool
    /// Third review: false when the promisor's URL is not https, ssh or http, or the repository has `http.*` keys; then a
    /// work-tree-writing verb is refused before spawn (M13).
    let partialCloneFetchMatchesPlainGit: Bool
    /// Third review: `.excludesOutsideRepository` when the staging verbs are unavailable here (M11b); nil otherwise.
    let stagingUnavailable: HostGitProfileFailure?
}

/// One carried key's new values after a profiled call (section 3.12.4, the config replay). Empty `values` means unset.
/// Step 0b: a `nil` element is an entry with no value (H3-D88).
struct HostGitConfigChange: Sendable, Equatable {
    let key: String
    let values: [String?]
}

/// Step 0b (H3-D88): `value == nil` is an entry written with no `=` (`[rerere]` then `enabled`), which git reads as `true` for a
/// boolean; it is never the same as `""`. Writers emit it as a bare name (`\t<name>`, or `-c <key>` on the command line).
struct HostGitKeyValue: Sendable, Equatable {
    let key: String
    let value: String?
}

/// Section 3.6.5. Values come only from system and global files outside every agent-writable root.
struct HostGitUserPrograms: Sendable, Equatable {
    var credentialHelpers: [HostGitKeyValue]   // credential.helper and credential.<url>.helper, in file order
    var sshCommand: String?
    var signing: [HostGitKeyValue]             // the keys of rows d1 and d2 the user sets
    var lfsFilter: [HostGitKeyValue]           // filter.lfs.{clean,smudge,process,required} the user sets
    var repositoryDefinesLFS: Bool
    var droppedEntries: Int
    var truncated: Bool

    static let none = HostGitUserPrograms(
        credentialHelpers: [], sshCommand: nil, signing: [], lfsFilter: [],
        repositoryDefinesLFS: false, droppedEntries: 0, truncated: false)
}

/// Section 3.7.
struct HostGitSpawnPolicy: Sendable, Equatable {
    let allowsLocalClone: Bool

    static let standard = HostGitSpawnPolicy(allowsLocalClone: false)
    static let allowingLocalClone = HostGitSpawnPolicy(allowsLocalClone: true)

    /// Set only around the "Convert to control" clone (`AppStore.runCloneIntoControl`).
    @TaskLocal static var current: HostGitSpawnPolicy = .standard

    #if DEBUG
    /// Tests only: a task-local override that wins over `current` when set (set by the `.localGitTransport` trait).
    @TaskLocal static var testOverride: HostGitSpawnPolicy?
    #endif
    /// `testOverride` (DEBUG) else `current`.
    static var effective: HostGitSpawnPolicy { get }
}

/// What the runner hands to `HostGitHardening.prepare` (section 3.1).
struct HostGitSpawnRequest: Sendable {
    let executable: HostGitExecutable
    let isGit: Bool                              // false for gh
    let arguments: [String]                      // after the credential splice
    let callerEnvironment: [String: String]      // after the credential splice
    let inheritedEnvironment: [String: String]
    let cwd: String
    let location: HostGitLocation?
    /// Section 3.3. `.appOwned` requires `readLocation`; the runner refuses before building the request otherwise.
    let profileKind: HostGitProfileKind
    let readLocation: HostGitReadLocation?       // the app-owned profile's `S`; nil for `.inertQuery` and `.noLocation`
    /// `<dataRoot>/host-git/global`, for `.noLocation` calls (section 3.12.2).
    let noLocationGlobalConfigPath: String
    let userPrograms: HostGitUserPrograms
    let gitLFSPath: String?
    let policy: HostGitSpawnPolicy
    let trust: HostGitTrustSnapshot
    /// Landing 2's row f; empty in landing 1.
    let extraPins: [String]
    /// Owner answer e7 (section 3.6.6): set by the app runner from `trust.keepsRepositoryPrograms(commonDirectory:)`;
    /// when true, `prepare` omits rows c1, c2, d1 and d2 and the snapshot's `GIT_SSH_COMMAND`, and keeps `GIT_SSH`.
    let keepsRepositoryPrograms: Bool
}

struct HostGitPreparedCommand: Sendable, Equatable {
    let executablePath: String
    let arguments: [String]
    let environment: [String: String]
}

/// What the runner checks after the process exits (section 3.5.4).
struct HostGitAfterCall: Sendable, Equatable {
    let location: HostGitLocation?
    let identity: HostGitLocationIdentity?
    let verbClass: HostGitVerbClass
    let verb: String
    /// Section 3.12.4: the profile used and `S/config`'s entries before the call (for the config replay); nil and empty
    /// otherwise. Third review: the revision's `adminDirectoriesBefore` is replaced by `fixUpPath`, the one path the app
    /// passed to `worktree add <path>` or `worktree move <old> <new>` (the fix-up touches nothing else), and `journaled`
    /// says a pending replay was written to the journal before the spawn (3.12.4, S0-10's config-writing calls).
    let profile: HostGitReadLocation?
    let profileConfigBefore: [HostGitKeyValue]
    let fixUpPath: String?
    let journaled: Bool
    /// The call's arguments after the verb, for the replay's rename detection (`remote rename X Y`).
    let arguments: [String]
    /// Dispatch check (H3-D104): for `worktree remove --force <path>`, the admin directory's name as the `<C>/worktrees`
    /// listing gives it, taken before the spawn (`HostGitProfile.listedAdminDirectoryName`); after a successful removal the
    /// runner removes that name's `S`. Nil for every other call, and nil when `<path>`'s location is refused or the listing gives
    /// no name (`listedAdminDirectoryName` throws): then the call runs as it would, nothing is removed after it, and the next
    /// build's `HostGitProfile.sweep` removes the orphaned `S` (data only).
    let removedAdminDirectoryName: String?
    static let nothing = HostGitAfterCall(
        location: nil, identity: nil, verbClass: .read, verb: "",
        profile: nil, profileConfigBefore: [], fixUpPath: nil, journaled: false, arguments: [],
        removedAdminDirectoryName: nil)
}

/// Thrown by the runners before anything is spawned. Landing 2 adds `case config([HostGitConfigFinding])`;
/// no `switch` over this type outside `Sources/NucleicCore/Git/HostGit*.swift` and `AppStore+HostGit.swift` may be exhaustive.
/// Every `repositoryHash:` value is `HostGitNotices.repositoryHash(commonDirectory:)` of the location's common directory
/// (8 hex digits, the `repo=` of section 3.13), never `HostGitProfile.repositoryKey` (H3-D118); nil in `location` when no
/// common directory was found.
enum HostGitRefusal: Error, LocalizedError, Sendable, Equatable, CustomStringConvertible {
    case location(HostGitLocationRefusal, repositoryHash: String?)
    case gitLFSMissing
    /// Section 3.10: a change was detected in this repository earlier in this run.
    case quarantined(repositoryHash: String)
    /// Section 3.12.2: the app-owned profile could not be built or used (M11). This revision; replaces
    /// `gitCannotDisableHooks`, which only alternative b of question h would bring back.
    case profileUnavailable(HostGitProfileFailure, repositoryHash: String)
    /// Section 3.12.2: a flag that would rewrite `shallow` through the profile's link.
    case shallowWriteInProfile(flag: String)
    /// Third review (3.12.4): `branch -m|-M|--move`, `worktree prune`, `worktree repair`; step 0b: `worktree remove` without
    /// `--force` and the `commit` forms the pre-check does not decide. `argument` is the verb or flag.
    case verbRefusedInProfile(argument: String)
    /// Third review (3.12.4, M13): a work-tree write in a partial clone whose fetch could not match plain git's.
    case partialCloneWrite(repositoryHash: String)
    /// Third review (3.12.4, M14; owner question i, answered a): `stash push` with a gitlink in the index.
    case stashWithGitlink(repositoryHash: String)
    /// The case's text in section 3.10's table of refusal texts (H3-D119): no path, no hash, no value; "this repository"
    /// in place of the display name; `flag` and `argument` shown only in the checked form that table gives.
    var description: String { get }
    /// H3-D122: forwards to `description`, so a path that reads `localizedDescription` shows the same text. Written with this
    /// body by wave 0's touch-up of the stubs (it is not a stub); part A writes `description`.
    var errorDescription: String? { description }
}

/// Section 3.10.
struct HostGitNotice: Sendable, Equatable {
    enum Kind: String, Sendable, Equatable, CaseIterable {
        case configRefused, locationRefused, localRemote, identityChanged, lfsMissing, unsupportedLayout
        case indexRefused        // M10, part K0
        case profileUnavailable  // M11
        case repositoryFilter    // M12
        case excludesOutside     // M11b, third review
        case partialClone        // M13, third review
        case stashGitlink        // M14, third review (owner question i)
    }
    let kind: Kind
    let commonDirectory: String?
    let workTree: String?
    let redactedKeys: [String]
    let verb: String
    /// A version ("2.54.1"), a remote name, or for `.lfsMissing` the fixed code `endpoint` (M6's variant, 3.11; H3-D119);
    /// never a path, URL or value.
    let detail: String?
}
```

**`Sources/NucleicCore/Git/HostGitTrust.swift` and `HostGitLocationResolver.swift` (new, part B).** `HostGitTrust` and
`HostGitQuarantine` go in `HostGitTrust.swift`; `HostGitLocationResolver` in `HostGitLocationResolver.swift` (H3-D102).

```swift
import Foundation

enum HostGitTrust {
    /// `override` when set; else the union of every live owner's snapshot (lock-protected, owners held weakly);
    /// `HostGitTrustSnapshot.initial(...)` until the first publish.
    static var current: HostGitTrustSnapshot { get }
    /// Replaces `owner`'s snapshot (an `AppStore`; section 3.2). An owner that has been deallocated drops out.
    static func publish(_ snapshot: HostGitTrustSnapshot, by owner: any AnyObject & Sendable)
    /// Unions `projects` into `owner`'s snapshot (launch recovery).
    static func merge(projects: [Project], by owner: any AnyObject & Sendable)
    /// Tests: wins over the union while set.
    @TaskLocal static var override: HostGitTrustSnapshot?
    /// Section 3.2: a canonical root whose `<root>/.git` counts as recorded while set.
    @TaskLocal static var pending: String?
    #if DEBUG
    /// Tests only (seam T1, section 5.3): a common directory whose canonical path starts with one of these prefixes
    /// counts as recorded. Set by the `.hostGitTestTrust` trait to `<canonical control base>/nucleic-tests-`.
    @TaskLocal static var testTrustedPrefixes: [String] = []
    #endif
}

/// Section 3.10: repositories in which a change was detected this run. In memory only. Keyed by
/// `HostGitProfile.repositoryKey(commonDirectory:)` (16 hex digits; H3-D118). Logs nothing: the caller that adds a key
/// logs LOG6 with `HostGitNotices.repositoryHash` and throws or posts with that short hash.
enum HostGitQuarantine {
    static func add(repositoryHash: String)
    static func contains(repositoryHash: String) -> Bool
}

enum HostGitLocationResolver {
    static let pointerReadLimit = 4096
    /// Section 3.5.1. `.success(nil)`: no location is needed or none exists outside every agent-writable root.
    static func resolve(
        cwd: String, args: [String], callerEnvironment: [String: String], trust: HostGitTrustSnapshot
    ) -> Result<HostGitLocation?, HostGitLocationRefusal>
    /// Steps 4 and 5 for a known work tree (used by the scratch mounts, section 3.8).
    static func checkWorkTree(_ workTree: String, trust: HostGitTrustSnapshot)
        -> Result<HostGitLocation, HostGitLocationRefusal>
    static func identity(of location: HostGitLocation) -> HostGitLocationIdentity?
    /// Third review: 3.5.1 step 5a alone, for a builder of `S` and for `HostGitWorktreeAdmin` (nil when it passes).
    static func checkCommonDirectoryChildren(_ commonDirectory: String) -> HostGitLocationRefusal?
    /// Third review: 3.5.1 step 3's link-free walk alone, for the pointer fix-up and the relocator's repair (3.12.4);
    /// nil when the path has a link below an agent-writable root.
    static func linkFreePath(_ path: String, trust: HostGitTrustSnapshot) -> String?
    /// Nil when unchanged (section 3.5.4).
    static func change(after location: HostGitLocation, since identity: HostGitLocationIdentity)
        -> HostGitLocationChange?
}
```

**`Sources/NucleicCore/Git/HostGitHardening.swift`, `HostGitExecutables.swift`, `HostGitUserPrograms.swift`,
`HostGitNotices.swift` (new, part C).** One declaration per file: `HostGitHardening` in `HostGitHardening.swift`,
`HostGitExecutables` in `HostGitExecutables.swift`, the actor `HostGitUserProgramCache` in `HostGitUserPrograms.swift` (the struct
`HostGitUserPrograms` itself is part A's, in `HostGitTypes.swift`), `HostGitNotices` in `HostGitNotices.swift` (H3-D102).

```swift
import Foundation

enum HostGitHardening {
    static let networkProtocols = "https:ssh:http"
    static let maxPrefixCount = 384
    /// githooks(5) at v2.56.0 (section 3.4), frozen by step 0.
    static let hookEvents: [String] = [
        "applypatch-msg", "pre-applypatch", "post-applypatch", "pre-commit", "pre-merge-commit",
        "prepare-commit-msg", "commit-msg", "post-commit", "pre-rebase", "post-checkout", "post-merge",
        "pre-push", "pre-receive", "update", "proc-receive", "post-receive", "post-update",
        "reference-transaction", "push-to-checkout", "pre-auto-gc", "post-rewrite", "sendemail-validate",
        "fsmonitor-watchman", "post-index-change",
    ]
    static func verbClass(of args: [String]) -> HostGitVerbClass
    /// Section 3.3 (H3-D55): `rev-parse`, `config`, `worktree list` and `remote` read forms are inert queries. Not `version`,
    /// which never has a location and is `.noLocation` (dispatch check, H3-D111).
    static let inertQueryVerbs: [String]
    /// Third review (3.3, H3-D73): the only arguments with which `rev-parse` stays inert; any other makes it profiled.
    static let inertRevParseArguments: [String]
    /// Third review (row g of 3.6.1, H3-D75): the verbs that stage or check out; only they get the required markers.
    static let stagingVerbs: [String]
    /// Section 3.3: `.noLocation` when `hasLocation` is false; `.inertQuery` for the inert list (with `rev-parse` only in
    /// the forms above); `.appOwned` otherwise.
    static func profileKind(of args: [String], hasLocation: Bool) -> HostGitProfileKind
    static func isBundleSource(args: [String], cwd: String) -> Bool
    /// Sections 3.6.1 to 3.6.4, 3.7 and 3.12.3. Pure: no file system access, no process. From the third review it also
    /// emits row g (from `request.readLocation?.requiredFilters`, staging verbs only), `GIT_OBJECT_DIRECTORY` for a located
    /// call and `GIT_NO_LAZY_FETCH=1` for an inert query.
    static func prepare(_ request: HostGitSpawnRequest) -> Result<HostGitPreparedCommand, HostGitRefusal>
    /// The fixed pins (rows a1 to a13, a15 to a17, and the fixed part of a14) as argv, for the parity test and the
    /// SDK copy's documentation.
    static func fixedPins() -> [String]
}

enum HostGitExecutables {
    /// Absolute entries of `path` outside every agent-writable root, in order, without duplicates (section 3.4).
    static func filteredSearchPath(_ path: String?, trust: HostGitTrustSnapshot) -> [String]
    /// First executable regular file named `name`, `realpath`-resolved, outside every agent-writable root.
    static func locate(_ name: String, in searchPath: [String], trust: HostGitTrustSnapshot) -> String?
    /// Locates, then probes `version` once per file identity (realpath, device, inode, size, mtime). On macOS a
    /// resolved `/usr/bin/git` is replaced by `xcrun --find git`'s result, keyed by `/var/db/xcode_select_link`'s
    /// target and `DEVELOPER_DIR` (section 3.4).
    static func git(searchPath: [String], trust: HostGitTrustSnapshot) async -> HostGitExecutable?
    /// The `version` probe's bound (step 0: a shim that sleeps would otherwise hang it).
    static let versionProbeTimeout: TimeInterval = 10
    /// `<NSTemporaryDirectory()>/nucleic-hostgit-empty`, created mode 0700.
    static func emptyWorkingDirectory() throws -> String
}

actor HostGitUserProgramCache {
    static let shared = HostGitUserProgramCache()
    static let lifetime: TimeInterval = 300
    static let maxHelpers = 8
    static let maxFilterEntries = 16
    /// `probe(args, cwd)` runs git through the runner with the fixed pins only (section 3.6.5).
    func programs(
        location: HostGitLocation, trust: HostGitTrustSnapshot,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> HostGitUserPrograms
    static func parse(zOutput: String, location: HostGitLocation, trust: HostGitTrustSnapshot) -> HostGitUserPrograms
}

enum HostGitNotices {
    static let dedupeInterval: TimeInterval = 600
    static func install(_ sink: @escaping @Sendable (HostGitNotice) -> Void)
    /// Dedupes per repository, kind and key set, then calls the sink.
    static func post(_ notice: HostGitNotice)
    /// Writes one host-git log line (section 3.13). A line with the same `dedupeKey` is written at most once
    /// per `dedupeInterval`; `nil` writes every time. Never throws, never blocks on a sink.
    static func log(_ line: String, dedupeKey: String?)
    static func redact(key: String) -> String
    /// First 8 hex digits of SHA-256 of the canonical common directory (log lines, section 3.13). Pure: hashes the UTF-8
    /// bytes of the string it is given, so it is the first 8 of `HostGitProfile.repositoryKey(commonDirectory:)`'s 16 digits
    /// for the same string. The only repository identifier that appears in a log line, a `HostGitRefusal` or a message;
    /// never a key of a set, lock or folder (H3-D118).
    static func repositoryHash(commonDirectory: String) -> String
}
```
Every app-side part writes section 3.13's lines through `HostGitNotices.log(_:dedupeKey:)` and creates no logger and no
de-duplication state of its own (H3-D123). The SDK side keeps its own logging, as before: neither 4.2 nor 3.13 says otherwise (4.2 says
only that an unknown version "is logged, not refused" and that a missing replay logs "one line"), the SDK's git files declare no
logger, and `HydrangeaCore` cannot see the app's internal `HostGitNotices`.

**`Sources/NucleicCore/Git/GitRunner.swift` (part D).** No public declaration changes. One new private method, called by `run`,
`runRedirected` and `runStreamingInput` in place of their environment preludes:

```swift
private func prepareSpawn(_ args: [String], _ env: [String: String], cwd: String) async throws
    -> (command: HostGitPreparedCommand, after: HostGitAfterCall, cleanup: @Sendable () -> Void)
```
and `public static var maxArguments: Int { maxSpawnArguments - 1 - HostGitHardening.maxPrefixCount }`. `pointAtExecutable` takes the
prepared absolute path. Wave 0 writes `prepareSpawn` as a stub directly after `withCredentials` (no caller yet, so nothing changes
at run time); the changes to `maxArguments`, `pointAtExecutable` and the three preludes are part D's (H3-D102).

**`Tests/NucleicCoreTests/Support.swift` (part D0, appended after the existing traits; H3-D120).** Frozen here because the `@Suite`
lines of other files, part D's and possibly part H's, name them. Wave 0 appends the two traits with stub bodies after the existing
traits (`IsolatedContainerSettingsTrait` at 139 and `SerializedHydrangeaNodeOverrideTrait` at 185, and their extensions; H3-D102).
Part D0 fills them in wave 1, before any other part's suite runs; from D0's report on, any part may name them, and before it no
suite names them. Each body only sets one task-local and calls `function`, so it reaches no stub and changes nothing before parts
B and D read the task-locals. Both task-locals exist only in `DEBUG`: in a build without it each `provideScope` just runs
`function`. The two `static var`s return `Self()`:

```swift
struct LocalGitTransportTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }
    /// Runs `function` inside `HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone)`.
    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws
}

extension Trait where Self == LocalGitTransportTrait {
    static var localGitTransport: Self { get }
}

/// Seam T1 (section 5.3): runs `function` inside `HostGitTrust.$testTrustedPrefixes.withValue([<canonical
/// ProjectCloner.controlBase>/nucleic-tests-])`, so `GitTestRepo(controlled: true)` fixtures are treated as recorded.
/// The canonical form is `GitWorktreeManager.canonical(ProjectCloner.controlBase) + "/nucleic-tests-"` (H3-D120).
struct HostGitTestTrustTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }
    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws
}

extension Trait where Self == HostGitTestTrustTrait {
    static var hostGitTestTrust: Self { get }
}
```

**`Sources/NucleicCore/Git/HostGitLFS.swift` (new, part I).**

```swift
import Foundation

enum HostGitLFS {
    /// Section 3.11: the augmented search path, filtered; nil when git-lfs is not found.
    static func executable(trust: HostGitTrustSnapshot) -> String?
    static func usesLFS(_ location: HostGitLocation, userPrograms: HostGitUserPrograms) -> Bool
    /// The app's own push forms: `<branch>`, `HEAD:refs/heads/<b>`, `<sha>:refs/heads/<b>`, after `push` and its options.
    static func pushSources(fromPushArgs args: [String]) -> (remote: String, sources: [String])?
    /// The argv and environment for `<abs git-lfs> push <remote> <sources…>` (pins passed as GIT_CONFIG_PARAMETERS).
    static func pushCommand(
        gitLFSPath: String, remote: String, sources: [String], prepared: HostGitPreparedCommand
    ) -> HostGitPreparedCommand
}

/// Part R5, appended to the same file by part I's writer (section 3.11).
extension HostGitLFS {
    /// As `pushCommand(gitLFSPath:remote:sources:prepared:)`, with `GIT_COMMON_DIR` set to `readLocation.commonDirectory`,
    /// so git-lfs reads `S/config` instead of the repository's config. Under this revision every push has a profile, so the
    /// runner always uses this form; the plain form remains for a push with no location (LOG8 `profile=`).
    static func pushCommand(
        gitLFSPath: String, remote: String, sources: [String], prepared: HostGitPreparedCommand,
        readLocation: HostGitReadLocation
    ) -> HostGitPreparedCommand
}
```

**`Sources/NucleicCore/Git/HostGitIndexGuard.swift` (new, part K0).** The file imports CryptoKit or Crypto in the same
`#if canImport(CryptoKit)` form as `SessionStorageArchiver.swift`; the declarations below need only Foundation.

```swift
import Foundation

enum HostGitIndexRefusal: String, Error, Sendable, Equatable, CaseIterable {
    case entryName = "entry-name"
    case splitIndex = "split-index"
    case extensionNotAllowed = "extension"
    case format
    case size
    case locked
    case dataRootExposed = "data-root"
}

enum HostGitObjectFormat: String, Sendable, Equatable, CaseIterable {
    case sha1, sha256
    var idLength: Int { get }   // 20 or 32
}

/// Section 3.14. Pure: no file system access, no process.
struct GitIndexFile: Sendable, Equatable {
    static let readLimit = 512 * 1024 * 1024
    let version: Int
    let entryCount: Int
    /// Signatures of the optional extensions the rewrite dropped (`TREE`, `REUC`, `UNTR`, `FSMN`, `EOIE`, `IEOT`, …).
    let droppedExtensions: [String]
    /// Entries as read, `sdir` kept, optional extensions dropped, trailing hash recomputed.
    let checkedBytes: [UInt8]

    static func checked(_ bytes: [UInt8], format: HostGitObjectFormat) -> Result<GitIndexFile, HostGitIndexRefusal>
    /// git's `verify_path` with `core.protectHFS` and `core.protectNTFS` on; `sparseDirectory` allows one trailing "/".
    static func isAllowedName(_ name: [UInt8], sparseDirectory: Bool) -> Bool
}

enum HostGitStaging {
    /// Section 3.14: takes `<GIT_DIR>/index.lock`, reads and checks the index, writes the app-owned copy, runs `body`
    /// with the copy's path (the body passes it as `GIT_INDEX_FILE`), then writes the copy back through the held lock.
    /// The body calls `beforeCommit` between its `add` and its `commit`; it throws when the work tree's identity
    /// changed (second critic, M3), after quarantining the repository: `HostGitQuarantine.add` with the 16-digit
    /// `repositoryKey`, LOG3 and LOG6 and notice M5 with the 8-digit `repositoryHash`, then
    /// `HostGitRefusal.quarantined(repositoryHash:)` with that 8-digit hash (H3-D118). Throws `HostGitIndexRefusal` or
    /// `HostGitRefusal`.
    static func withCheckedIndex<T: Sendable>(
        workTree: String, trust: HostGitTrustSnapshot, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String,
        _ body: @Sendable (_ indexPath: String, _ beforeCommit: @Sendable () throws -> Void) async throws -> T
    ) async throws -> T
}
```

**`Sources/NucleicCore/Runtime/ScratchContainerMounts.swift` (new, part G).**

```swift
import Foundation
import HydrangeaWorkspaces

enum ScratchContainerMounts {
    enum Refusal: String, Error, Sendable, Equatable, CaseIterable {
        case noParentContainer, worktreeNotCovered, nestedRoot, pointerMismatch, gitEntryNotRegular
        case rootMoved, worktreeMoved
    }
    /// Section 3.8, steps 1 to 5 and 7.
    static func select(
        worktree: String, parent: ContainerSpec?, recordedProjectRoot: String?, trust: HostGitTrustSnapshot
    ) -> Result<[ContainerSpec.Mount], Refusal>
    /// Step 6, immediately before `ensureRunning`.
    static func verifyAtMountTime(_ mounts: [ContainerSpec.Mount], worktree: String) -> Refusal?
    /// M9 and its variants.
    static func agentMessage(_ refusal: Refusal) -> String
}
```
`NucleicPlatformTools.handleLinuxContainerCall(_:defaultImage:hostWorktree:)` gains two parameters,
`parentSpec: ContainerSpec?, recordedProjectRoot: String?`, after `hostWorktree:`; it has one caller (the registration at
`NucleicPlatformTools.swift:692-702`, the call at 699-700) and no test calls it; that change is part G's. `SessionController` gains
`static func vmShareRoots(for project: Project?) -> [String]`, which the private instance property calls (H3-D14); wave 0 writes the
new function as a stub directly after the property, and part G fills it and makes the property call it (H3-D102).

**`Sources/NucleicCore/AppStore+HostGit.swift` (new, part J).**

```swift
import Foundation

extension AppStore {
    /// Installs the notice sink (`[weak self]`, hops to the main actor). Called from `activateConflictArbitration()`.
    func activateHostGitNotices()
    /// Publishes `HostGitTrustSnapshot.make(projects:controlBase:sessionsRoot:)` for the current `projects`,
    /// as `HostGitTrust.publish(_:by: self)` (an `@MainActor` class is `Sendable`).
    func publishHostGitTrust()
    func presentHostGitNotice(_ notice: HostGitNotice)
    /// The banner text of `notice` (section 3.10), with `projectName` in place of `<repository>`. Pure; `nonisolated`
    /// (H3-D121), so tests call it directly. `presentHostGitNotice` finds the project by `notice.commonDirectory`, never by a
    /// hash (H3-D119).
    nonisolated static func hostGitNoticeText(_ notice: HostGitNotice, projectName: String, isNucleicControlled: Bool)
        -> String
}
```

**Option R (part R1 writes it; R2, R5 and R6 consume it; landing 1).** `Sources/NucleicCore/Git/HostGitReadRepository.swift`
(new). This revision drops `HostGitReadScope` (part R3 is not built) and replaces option R's two key lists by
`HostGitProfileKeys` (R6's file, below):

```swift
import Foundation

enum HostGitReadRepository {
    /// Step 0b (H3-D87): the `S` of `location`'s git directory (`HostGitProfile.profileDirectory(commonDirectory:
    /// adminDirectoryName:dataRoot:)` with the name from `HostGitProfile.listedAdminDirectoryName`, H3-D98, H3-D104), with the
    /// entries of 3.12.2 (every link, the copies, `config`, `config.worktree-carried` when needed, and `global`), built
    /// into a temporary sibling and renamed into place by one actor per common directory, or refreshed when a stamp
    /// changed (its own stamps included: the admin directory's identity and its `config.worktree`); each build or refresh
    /// also runs `HostGitProfile.sweep`. `keepsRepositoryPrograms` carries the e7 keys (3.6.6). A failure is logged (LOG13)
    /// and returned.
    static func readLocation(
        for location: HostGitLocation, userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot,
        keepsRepositoryPrograms: Bool, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> Result<HostGitReadLocation, HostGitProfileFailure>
    /// `<dataRoot>/host-git/global`: the user's carried keys only, for the no-location calls of 3.3.
    static func noLocationGlobal(userPrograms: HostGitUserPrograms, trust: HostGitTrustSnapshot, dataRoot: URL) throws -> String
    /// The name of the file `S/config` includes for the git directory's own carried `config.worktree` keys (step 0b).
    static let worktreeKeysFileName = "config.worktree-carried"
    /// Pure: the `S/config` text: `core.bare` (`true` when `isBare`, step 0b, H3-D95; else `false`), the carried repository
    /// entries of `<C>/config` and, when exempt, the e7 entries, every value quoted and escaped as 3.12.2 says and a `nil`
    /// value written as a bare name (step 0b, H3-D88); then `[include] path = <worktreeKeysFileName>` when
    /// `includesWorktreeKeys`. Third review: the required markers are no longer written here (they are row g of 3.6.1), so
    /// the `requiredFilters:` parameter of the revision is removed. Throws `HostGitProfileFailure.unwritableEntry` for an
    /// entry git's syntax cannot hold safely.
    static func configText(carried: [HostGitKeyValue], exemptEntries: [HostGitKeyValue], isBare: Bool,
                           includesWorktreeKeys: Bool) throws -> String
    /// Pure (step 0b, H3-D87): the text of `S/config.worktree-carried`, the git directory's own carried `config.worktree`
    /// entries, escaped and throwing as `configText`.
    static func worktreeKeysText(_ carried: [HostGitKeyValue]) throws -> String
    /// Pure: the `S/global` text: the user's carried entries (system, then global), the user's driver definitions,
    /// the user's LFS filter and, when exempt, the user's e7 entries; escaped and throwing as `configText`.
    static func globalText(carried: [HostGitKeyValue], userDrivers: [HostGitKeyValue], lfsFilter: [HostGitKeyValue],
                           exemptEntries: [HostGitKeyValue]) throws -> String
    /// Pure: `"<value>"` with `\`, `"`, newline, tab and backspace escaped as git's parser reads them; nil for a NUL.
    static func quotedValue(_ value: String) -> String?
    /// Pure (step 0b, H3-D88): the entries of `git config --null --list` output; an entry is split at its first newline
    /// only when it has one, and an entry with none is valueless (`value == nil`).
    static func parseListing(_ output: [UInt8]) -> [HostGitKeyValue]
    /// Pure: the read-back check of 3.12.2: `listing` (from `git config --file <tmp> --null --list`) equals `intended`,
    /// in order and byte for byte; a `nil` value matches only `nil` (step 0b).
    static func readBackMatches(listing: [HostGitKeyValue], intended: [HostGitKeyValue]) -> Bool
    /// Pure: every `<d>` under which `entries` define a `filter.<d>.*` key, minus `lfs` when `lfsDefinedElsewhere`.
    static func requiredFilterNames(_ entries: [HostGitKeyValue], lfsDefinedElsewhere: Bool) -> [String]
    /// Third review (3.12.2, chain 29): whether a repository's own `core.excludesFile` or `core.attributesFile`, already
    /// resolved to a canonical path, is copied or makes the staging verbs unavailable.
    static func namedFileSource(_ path: String, location: HostGitLocation, trust: HostGitTrustSnapshot)
        -> HostGitNamedFileSource
    /// Dispatch check (H3-D99, H3-D106, H3-D117): the launch sweep. Removes every entry of `<dataRoot>/host-git` whose name is
    /// 16 hex digits and is no recorded common directory's hash, recursively by the descriptor removal the per-git-directory
    /// sweep uses (`HostGitDescriptorFiles.removeTree`; a link removed as an entry). Never touches `<dataRoot>/host-git/sdk`
    /// or anything below it (the SDK's own profile folders; H3-D117). Each under `HostGitRepositoryLock.forRepository(hash:)`, re-checking `HostGitTrust.current` inside the lock. Called once,
    /// by `HostGitLaunchRecovery.run`. Returns how many folders it removed (LOG13 `event=swept`); never throws.
    static func sweepUnrecordedRepositories(dataRoot: URL) async -> Int
}

/// Third review (3.12.2).
enum HostGitNamedFileSource: String, Sendable, Equatable, CaseIterable {
    case copy                                   // inside the work tree or C, or outside every agent-writable root
    case stagingUnavailable = "staging-unavailable" // inside another agent-writable root, or not a readable regular file
}

/// Dispatch check (H3-D105): the per-`C` actor of 3.12.2, declared. One per repository hash (the 16 hex digits of
/// SHA-256 of the canonical common directory that name `P`), process-wide. An async lock: waiters are served in order; it is
/// not reentrant, so a holder never calls a function that takes it again (R2 takes it after `readLocation` returns). Its state
/// is lock-protected: R1 may write the conformance as `@unchecked Sendable` and add private storage (the per-hash registry, the
/// waiter queue); that is not a signature change (the stub has no stored property).
final class HostGitRepositoryLock: Sendable {
    /// `hash` is `HostGitProfile.repositoryKey(commonDirectory:)` (or a folder name the launch sweep found).
    static func forRepository(hash: String) -> HostGitRepositoryLock
    func withLock<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T
}
```

**The profile's after-steps (part R6; landing 1).** `Sources/NucleicCore/Git/HostGitProfile.swift` (new):

```swift
import Foundation

enum HostGitProfileKeys {
    /// Section 3.12.2, in the notation of its matcher (step 0b, H3-D91): `s.n`, `s.*`, `s.X.n` (`X` `*` or a literal, `n` a
    /// literal or `*`), `s.**`, `s.X.**`; sections and names lowercased. Five constants (H3-D108): `carried`, `neverCarried`
    /// and `irrelevant` classify every key of `Tests/NucleicCoreTests/Fixtures/git-config-keys.txt`; `userFilesOnly` and
    /// `exemptOnly` narrow or widen by source. Part R6 writes all five and the fixture.
    static let carried: [String]
    static let neverCarried: [String]
    /// Step 0b (H3-D94): carried only from the user's system and global files (`http.**`, `protocol.version`,
    /// `transfer.fsckobjects`, `fetch.fsckobjects`, `fetch.fsck.*`); a subset of the keys `carried` matches.
    static let userFilesOnly: [String]
    /// Owner answer e7 (section 3.6.6): carried only for an exempt location; a subset of the keys `neverCarried` matches.
    static let exemptOnly: [String]
    /// Third review (the first critic's S3): documented keys that are neither, each with a one-line reason in a comment;
    /// step 0b: by group, as 3.12.2 lists them.
    static let irrelevant: [String]
    /// Third review (S6): the lock timeouts carried from the repository are capped at this many milliseconds.
    static let lockTimeoutCapMilliseconds = 5000
    /// Pure (step 0b): `key` as `git config --null --list` prints it, against one pattern; a literal subsection compares byte
    /// for byte when `caseInsensitiveSubsection` is false (`carried`) and ASCII case-insensitively when true (`neverCarried`).
    static func matches(_ pattern: String, key: String, caseInsensitiveSubsection: Bool) -> Bool
    /// A `carried` pattern matches and no `neverCarried` pattern does (step 0b: `neverCarried` wins; neither: not carried).
    static func isCarried(_ key: String) -> Bool
}

/// Third review (3.12.4): a subsection the command renamed, which the replay renames instead of removing.
struct HostGitSectionRename: Sendable, Equatable {
    let from: String   // for example `remote.old`
    let to: String     // `remote.new`
}

/// Third review (3.12.4): everything the replay applies to the copy of `<C>/config`, in this order.
struct HostGitReplayPlan: Sendable, Equatable {
    let renames: [HostGitSectionRename]
    let removals: [String]               // whole subsections, only for `remote remove` and `branch -d|-D`
    let changes: [HostGitConfigChange]   // carried keys only
    var isEmpty: Bool { get }
}

/// Step 0b (3.12.4, H3-D89): what the runner does before a `commit`.
enum HostGitCommitPrecheck: Sendable, Equatable {
    case none                    // the call already carries `--allow-empty`: run it as it is
    case index                   // `diff --cached --quiet`, then `--allow-empty` when it exits 1
    case paths([String])         // `diff --quiet HEAD -- <paths>` in `runSpliced` batches, then `--allow-empty`
}

enum HostGitProfile {
    /// Flags refused in the profile because git would replace the `shallow` link (section 3.12.2).
    static let shallowWritingFlags: [String]
    /// Third review (3.12.4): the verb or flag the profile refuses in `args` (`branch -m|-M|--move`, `worktree prune`,
    /// `worktree repair`, a shallow-writing flag; step 0b: `worktree remove` without `--force`, and the `commit` forms
    /// that `commitPrecheck` does not decide); nil when none.
    static func refusedArgument(in args: [String]) -> String?
    /// Pure (step 0b): for a `commit` that `refusedArgument` allows, the pre-check of 3.12.4. `pathspecFilePaths` are the
    /// paths `runPathspecFile` was given (nil for `run`); paths after `--` in `args` count as a pathspec too.
    static func commitPrecheck(_ args: [String], pathspecFilePaths: [String]?) -> HostGitCommitPrecheck
    /// Pure (dispatch check, H3-D104): the first 16 hex digits of SHA-256 of the canonical common directory, the name of its
    /// per-repository folder `P` and the key of its `HostGitRepositoryLock`; also the key of `HostGitQuarantine` (H3-D118).
    /// Hashes the UTF-8 bytes of the string it is given, as `HostGitNotices.repositoryHash` does. Never logged or shown.
    static func repositoryKey(commonDirectory: String) -> String
    /// Pure (step 0b, H3-D87; split by the dispatch check, H3-D104): path arithmetic only. `adminDirectoryName == nil` gives
    /// `<dataRoot>/host-git/<repositoryKey>/main` (a main checkout or a bare location); a name gives `…/wt-<16 hex of SHA-256 of
    /// the name>`. The name must be one the `<C>/worktrees` listing gave (H3-D98). Callers: R1's builder (with the name from
    /// `listedAdminDirectoryName`), `sweep` and `HostGitWorktreeAdmin` (names they listed), `removeProfile`.
    static func profileDirectory(commonDirectory: String, adminDirectoryName: String?, dataRoot: URL) -> String
    /// Impure (H3-D98, H3-D104): nil for a main checkout or a bare location; for a linked worktree, the name of the entry of
    /// `<C>/worktrees` (listed through a descriptor opened with the identity step 5a took) whose identity equals
    /// `identity.admin`. Throws `HostGitProfileFailure.buildFailed` when no listed entry has that identity. Callers: R1's
    /// `readLocation` before every build or refresh, and the runner (R2) before `worktree remove --force <path>`, for `<path>`'s
    /// location (kept in `HostGitAfterCall.removedAdminDirectoryName`).
    static func listedAdminDirectoryName(location: HostGitLocation, identity: HostGitLocationIdentity) throws -> String?
    /// Step 0b: removes the `S` of `<C>/worktrees/<adminDirectoryName>` (through a descriptor of the per-repository folder,
    /// links removed as entries); nothing when it does not exist. `adminDirectoryName` is a listed name (H3-D104).
    static func removeProfile(commonDirectory: String, adminDirectoryName: String, dataRoot: URL) throws
    /// Step 0b: removes every `wt-<h>` folder of `C`'s per-repository folder whose `h` matches no admin directory's name in
    /// `<C>/worktrees` (listed through a descriptor; each listed name hashed by `profileDirectory(commonDirectory:
    /// adminDirectoryName:dataRoot:)`). Called under the repository's `HostGitRepositoryLock` by every build and refresh.
    static func sweep(location: HostGitLocation, dataRoot: URL) throws
    /// Pure: the config replay (3.12.4). Carried keys whose value lists differ between the two listings of `S/config`.
    static func replayChanges(before: [HostGitKeyValue], after: [HostGitKeyValue]) -> [HostGitConfigChange]
    /// Pure (third review): the plan for one call, with `remote rename X Y` (and `branch -m|-M X Y`) as a rename and
    /// `remote remove`/`branch -d|-D` as the only removals; `verb` and `arguments` are the call's.
    static func replayPlan(before: [HostGitKeyValue], after: [HostGitKeyValue], verb: String, arguments: [String])
        -> HostGitReplayPlan
    /// Pure: the `git config --file <configFile> …` argument lists that apply `plan` (renames first).
    static func replayArguments(_ plan: HostGitReplayPlan, configFile: String) -> [[String]]
    /// Third review (3.12.4, chain 28): applies `plan` to a copy of `<C>/config` and installs it under `config.lock`
    /// through a descriptor of C whose identity equals `identity.common`. `probe(args, cwd)` runs `git config --file
    /// <copy> …` with no location. Returns false when it gave up (LOG18 `replay=lost`); throws only for the copy's I/O.
    static func applyReplay(
        _ plan: HostGitReplayPlan, location: HostGitLocation, identity: HostGitLocationIdentity, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async throws -> Bool
    /// Pure: the bytes a `.git` file must hold when `content` names `<profileCommonDirectory>/worktrees/<n>`; else nil.
    static func fixedPointer(_ content: [UInt8], profileCommonDirectory: String, commonDirectory: String) -> [UInt8]?
    /// Third review (3.12.4, chain 27): the fix-up of the one path the app passed to `worktree add` or `worktree move`,
    /// by descriptor writes after the link-free walk, with the `config.worktree` copy into its admin directory (step 0b:
    /// the calling git directory's file, without `core.bare` entries that are `true` and without any `core.worktree`).
    /// Replaces the revision's `fixUpWorktrees(location:profile:adminDirectoriesBefore:)`. True when `.git` was rewritten.
    static func fixUpWorktree(
        location: HostGitLocation, profile: HostGitReadLocation, path: String, trust: HostGitTrustSnapshot
    ) throws -> Bool
    /// Dispatch check (H3-D105): the launch half of 3.12.4. As `fixUpWorktree`, for a `.git` at `path` naming
    /// `<P>/<s>/worktrees/<n>`, where `P` is `location.commonDirectory`'s per-repository folder under `dataRoot` and `<s>` any
    /// one component (the `S` of whichever git directory ran the `worktree add`); rewrites it to `<C>/worktrees/<n>` by the same
    /// descriptor method, after the same link-free walk. No `config.worktree` copy (3.12.4). True when `.git` was rewritten.
    static func fixUpWorktreeAtLaunch(
        location: HostGitLocation, path: String, dataRoot: URL, trust: HostGitTrustSnapshot
    ) throws -> Bool
}

/// Third review (3.12.4, S4): pending replays across a crash, under `<dataRoot>/host-git/journal`. Dispatch check (H3-D105):
/// an entry also records the `S` the call ran in, because from step 0b there is one per git directory.
enum HostGitReplayJournal {
    static func record(_ before: [HostGitKeyValue], verb: String, arguments: [String], commonDirectory: String,
                       profileDirectory: String, dataRoot: URL) throws
    /// The recorded before-listing, verb, arguments and `S`; nil when nothing is pending.
    static func pending(commonDirectory: String, dataRoot: URL)
        -> (before: [HostGitKeyValue], verb: String, arguments: [String], profileDirectory: String)?
    static func clear(commonDirectory: String, dataRoot: URL)
}

/// Dispatch check (H3-D105, H3-D106): the launch step of 3.12.4 and the completion of a pending replay, in one place.
enum HostGitLaunchRecovery {
    /// Completes `location.commonDirectory`'s pending journal entry, if any: lists the recorded `S/config` (`probe` runs
    /// `git config --file <S>/config --null --list` with no location), plans the replay against the recorded before-listing
    /// (`HostGitProfile.replayPlan`) and installs it with `HostGitProfile.applyReplay` under `identity`; the entry is cleared
    /// whatever the outcome. The caller holds the repository's `HostGitRepositoryLock`, so every `probe` call here (and in
    /// `applyReplay`) runs with `cwd` = `HostGitExecutables.emptyWorkingDirectory()`: inside the repository a `config --file`
    /// form is profiled (3.3), and its `readLocation` would wait on the held lock. Returns LOG18's `replay=` value
    /// (`ok`, `lost` or `none`). Called by the runner (R2) before the next profiled call in a repository with a pending entry,
    /// and by `run`.
    static func completePendingReplay(
        location: HostGitLocation, identity: HostGitLocationIdentity, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async -> String
    /// Part J's one launch call, from `recoverInterruptedGitOperations` after `HostGitTrust.merge`. For each distinct project
    /// root of `worktrees`, and for every other recorded common directory of `trust`, under that repository's lock: resolves the
    /// main checkout's location (`HostGitLocationResolver.checkWorkTree`; a refusal skips that repository and is logged as LOG2),
    /// `completePendingReplay`, then `HostGitProfile.fixUpWorktreeAtLaunch` for each of that root's worktree paths. Then
    /// `HostGitReadRepository.sweepUnrecordedRepositories` once (H3-D99; the app's own folders only, H3-D117). Never throws; logs LOG18 per repository.
    static func run(
        worktrees: [(projectRoot: String, worktreePath: String)], trust: HostGitTrustSnapshot, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String
    ) async
}
```

**`Sources/NucleicCore/Git/HostGitDescriptorFiles.swift` (new, part R6; third review).** The file imports `Darwin`, `Glibc` or
`Musl` in the same `#if canImport` form as `SessionFileOpen.swift`; the declarations below need only Foundation. Every function
works relative to a descriptor and opens every entry with `O_NOFOLLOW`; errors are `SessionFileOpen.Failure`. The descriptor code is
`#if !os(Windows)`, as `SessionFileOpen`'s is (`createExclusive` has no Windows branch). On Windows, which is read and not compiled
(5.3), the same signatures get the Foundation fallback by path that 5.1 asks of every POSIX call (the `Int32` is then an app-side
handle naming a path): today's behaviour there, none of the protection; Windows stays unproven (10.7; dispatch check, H3-D115).
Parts K0 (3.14), R7 (`excludeNucleicDir`) and R8's SDK copy follow the same rule.

```swift
import Foundation

enum HostGitDescriptorFiles {
    /// `open(path, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`; throws when `expected` is given and the identity differs.
    static func openDirectory(_ path: String, expected: SessionFileOpen.Identity?) throws -> Int32
    /// `openat(directory, name, O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`; `name` must be one path component.
    static func openDirectory(named name: String, in directory: Int32) throws -> Int32
    /// Dispatch check (H3-D109): `mkdirat(directory, name, mode)` when `name` is absent, then `openDirectory(named:in:)`; an
    /// existing entry that is not a real directory refuses. For `excludeNucleicDir`'s `info` (part R7).
    static func openOrCreateDirectory(named name: String, in directory: Int32, mode: Int) throws -> Int32
    /// `openat(… O_NOFOLLOW)`, a regular file of at most `limit` bytes, read without blocking on a FIFO.
    static func readRegularFile(named name: String, in directory: Int32, limit: Int) throws -> Data
    /// Writes `contents` to a new temporary entry in `directory`, `fsync`s it and `renameat`s it onto `name`.
    static func replaceFile(named name: String, in directory: Int32, contents: Data) throws
    /// git's lock protocol: `openat(directory, "<name>.lock", O_CREAT | O_EXCL | O_NOFOLLOW)`, retried every 50 ms for
    /// up to `retryFor` seconds. Returns the lock's descriptor.
    static func lock(named name: String, in directory: Int32, retryFor: TimeInterval) throws -> Int32
    /// Writes `contents` into the held lock, `fsync`s it and renames `<name>.lock` onto `name`, then closes it.
    static func commitLock(named name: String, in directory: Int32, lockDescriptor: Int32, contents: Data) throws
    /// Removes `<name>.lock` and closes it.
    static func abandonLock(named name: String, in directory: Int32, lockDescriptor: Int32)
    /// Removes the entry `name` and, when it is a directory, everything below it, with `unlinkat` relative to descriptors
    /// opened `O_NOFOLLOW`; a link is removed as an entry, never followed.
    static func removeTree(named name: String, in directory: Int32) throws
    static func close(_ descriptor: Int32)
}

/// Third review (3.12.4, chain 26 and 27): the worktree administration the app does itself instead of host git.
enum HostGitWorktreeAdmin {
    /// Removes the admin directory under `<C>/worktrees` whose `gitdir` names `<path>/.git`, only when `path` no longer
    /// exists, and (step 0b) its `S`. True when one was removed (LOG18 `pruned=`).
    static func prune(location: HostGitLocation, path: String, dataRoot: URL) throws -> Bool
    /// Removes `<C>/worktrees/<name>` and (step 0b) its `S`; `name` must be one path component. Dispatch check (H3-D104): the
    /// entry opened under `name` is matched by identity in the `<C>/worktrees` listing, and the listed name is what is removed
    /// and whose `S` goes, so a spelling that differs in case removes the right `S`.
    static func removeAdminDirectory(location: HostGitLocation, named name: String, dataRoot: URL) throws
    /// Safe-move's repair of one recorded worktree: writes `<worktreePath>/.git` and its admin directory's `gitdir`.
    static func repair(location: HostGitLocation, worktreePath: String, trust: HostGitTrustSnapshot) throws
}
```

**Landing 2 (part K), not built under the recommended answer to question h (H3-D57); frozen only if the owner chooses
alternative b or c (not chosen: owner, 2026-11-16).** `Sources/NucleicCore/Git/GitConfigFileParser.swift`, `HostGitConfigPolicy.swift`,
`HostGitRepositoryGuard.swift` (new):

```swift
import Foundation

struct GitConfigEntry: Sendable, Equatable {
    let section: [UInt8]          // lowercased
    let subsection: [UInt8]?      // byte for byte
    let name: [UInt8]             // lowercased
    let value: [UInt8]?
    let file: String
    let line: Int
}
struct GitConfigParseError: Error, Sendable, Equatable { let file: String; let line: Int }
enum GitConfigFileParser {
    static func parse(_ bytes: [UInt8], file: String) throws -> [GitConfigEntry]
}
enum HostGitConfigReason: String, Sendable, Equatable, CaseIterable {
    case programKey, unknownKey, unknownSection, hookKey, aliasKey, mergeDriver, urlScopedFileKey
    case unreadableFile, notRegularFile, includeLimit, tamper, quarantined
}
struct HostGitConfigFinding: Sendable, Equatable {
    let redactedKey: String
    let reason: HostGitConfigReason
}
enum HostGitConfigPolicy {
    /// `strict` is `(executable.isAboveCeiling || executable.version == nil) && verbClass != .read` (owner answer g, 3.9.3).
    static func evaluate(
        _ entries: [GitConfigEntry], verbClass: HostGitVerbClass, isMerging: Bool, strict: Bool
    ) -> [HostGitConfigFinding]
    /// Row f of 3.6.1, at most 16 names (section 3.9.4).
    static func emptyPins(for entries: [GitConfigEntry], attributeDriverNames: [String], hookPolicy: HostGitHookPolicy)
        -> [String]?
}
struct HostGitFileStamp: Sendable, Equatable {
    let path: String
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modified: Int64
    let changed: Int64
}
struct HostGitGuardTicket: Sendable, Equatable {
    let location: HostGitLocation
    let stamps: [HostGitFileStamp]
    let verb: String
    let extraPins: [String]
}
enum HostGitRepositoryGuard {
    /// Throws `HostGitRefusal.config(...)`.
    static func admit(args: [String], location: HostGitLocation, executable: HostGitExecutable,
                      trust: HostGitTrustSnapshot) throws -> HostGitGuardTicket
    static func settle(_ ticket: HostGitGuardTicket)
    /// `executable` is the git that will run the work: for the Hydrangea gate, the SDK runner's (section 3.9.7).
    static func verdict(forWorkTree path: String, verbClass: HostGitVerbClass, executable: HostGitExecutable)
        -> [HostGitConfigFinding]
}
```
and `HostGitRefusal` gains `case config([HostGitConfigFinding])` (part K, in `HostGitTypes.swift`, the enum only).

### 4.2 The SDK (`HydrangeaCore`, `package`)

**`hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift` (new, part E).**

```swift
import Foundation

package enum HostGitHardening {
    package static let maxPrefixCount = 384
    #if DEBUG
    /// Tests only (section 3.7): allows `file` for non-bundle sources while set. Task-local, never process-wide.
    @TaskLocal package static var testLocalTransport: Bool = false
    /// Tests only (seam T6, section 3.12.7): carries the repository's `filter.<d>.*` definitions into `S`.
    @TaskLocal package static var testCarriesRepositoryFilters: Bool = false
    #endif
    package static let hookEvents: [String]   // identical to the app's list
    package static func verbClass(of args: [String]) -> HostGitSDKVerbClass
    package static func fixedPins() -> [String]
    package static func isBundleSource(args: [String], cwd: String) -> Bool
    /// Absolute entries only, minus any entry inside the work tree that contains `cwd` (the SDK has no trust
    /// snapshot, see 4.3), in order, without duplicates.
    package static func filteredSearchPath(_ path: String?, cwd: String) -> [String]
    /// The structural location rule with the SDK's form of the link-free walk (section 3.5.3). Nil location: none
    /// needed or found.
    package static func location(cwd: String, args: [String]) -> Result<(workTree: String?, gitDirectory: String,
        commonDirectory: String)?, HostGitSDKRefusal>
    /// `profileCommonDirectory` is the SDK's `S` (part R8) for a profiled call, nil for an inert query or no location.
    /// Third review: `requiredFilters` gives row g for staging verbs; `commonDirectory` (nil with no location) gives
    /// `GIT_OBJECT_DIRECTORY`, and an inert query gets `GIT_NO_LAZY_FETCH=1`.
    package static func prepare(
        args: [String], callerEnvironment: [String: String], inheritedEnvironment: [String: String],
        cwd: String, gitVersion: String?, profileCommonDirectory: String?, requiredFilters: [String],
        commonDirectory: String?
    ) -> Result<(arguments: [String], environment: [String: String]), HostGitSDKRefusal>
    /// True when the resolved file name is `git` or `git.exe`; anything else is passed through (section 3.1 step 2).
    package static func isGit(resolvedPath: String) -> Bool
}

package enum HostGitSDKVerbClass: String, Sendable, Equatable, CaseIterable {
    case read
    case hookFiring = "hook-firing"
    case network
}

/// This revision: `gitCannotDisableHooks` is gone (nothing is refused by version); `profileUnavailable` is new.
/// Third review: `linkBelowRoot` (3.5.1 step 5a), `verbRefusedInProfile` (3.12.4) and `partialCloneWrite` are new.
package enum HostGitSDKRefusal: String, Error, Sendable, Equatable, CaseIterable {
    case pointerMismatch, gitEntryNotRegular, profileUnavailable
    case linkBelowRoot, verbRefusedInProfile, partialCloneWrite
}
```

**`hydrangea/Sources/HydrangeaCore/Support/HostGitProfile.swift` (new, part R8; section 3.12.7).**

```swift
import Foundation

package enum HostGitSDKProfile {
    /// The key the app's `searchEnvironmentAugmenter` adds; read only from the augmenter's output.
    package static let rootEnvironmentKey = "HYDRANGEA_HOSTGIT_PROFILE_ROOT"
    /// Identical to the app's `HostGitProfileKeys` lists (the parity test compares them). Dispatch check (H3-D114): with
    /// `userFilesOnly`, so the SDK, like the app, never carries the repository's own `http.**` or fsck keys; the SDK has no
    /// `exemptOnly` (no e7) and needs no `irrelevant` (the classification test is the app's).
    package static let carried: [String]
    package static let neverCarried: [String]
    package static let userFilesOnly: [String]
    /// As the app's (no `version`, H3-D111).
    package static let inertQueryVerbs: [String]
    /// Third review: identical to the app's `HostGitHardening.inertRevParseArguments` and `stagingVerbs`.
    package static let inertRevParseArguments: [String]
    package static let stagingVerbs: [String]
    /// The root: the augmenter's value when present (empty means refuse); else `<NSTemporaryDirectory()>/
    /// hydrangea-host-git-<uid>`, mode 0700, owner checked. Nil when no usable root exists.
    package static func root(augmentedSearchEnvironment: [String: String]?) -> String?
    /// Builds or refreshes `S` for the location under `root`, with the same layout as the app's (3.12.2): `HEAD` a link,
    /// step 5a before every build, escaped and read-back `config`, the refresh protocol. Third review: the result also
    /// carries the required filter names for row g. Step 0b: the `S` of `gitDirectory` (`<root>/<16 hex of C>/main`, or
    /// `/wt-<16 hex of the admin directory's name>`), with `config.worktree-carried`, valueless entries as bare names,
    /// `core.bare = true` when `isBare`, and the sweep of 3.12.2. Dispatch check (H3-D104): the name is the listed one, from
    /// `listedAdminDirectoryName`, and the path is `profilePath`'s; this function is the SDK's builder, not path arithmetic.
    package static func profileDirectory(
        commonDirectory: String, gitDirectory: String, isBare: Bool, root: String, gitExecutable: String
    ) async -> Result<(directory: String, requiredFilters: [String]), HostGitSDKRefusal>
    /// Pure (H3-D104): the app's `HostGitProfile.profileDirectory(commonDirectory:adminDirectoryName:dataRoot:)` under `root`.
    package static func profilePath(commonDirectory: String, adminDirectoryName: String?, root: String) -> String
    /// Impure (H3-D98 in the SDK, H3-D104): nil when `gitDirectory == commonDirectory`; else the name of the entry of
    /// `<commonDirectory>/worktrees`, listed through a descriptor, whose identity equals the `lstat` of `gitDirectory`;
    /// `.profileUnavailable` when none has it. Used by the builder, and by E's runner code before `worktree remove --force`
    /// (there a failure removes nothing after the call; the SDK's sweep at the next build removes the orphaned `S`).
    package static func listedAdminDirectoryName(commonDirectory: String, gitDirectory: String)
        -> Result<String?, HostGitSDKRefusal>
    /// Step 0b: removes the `S` of `<C>/worktrees/<adminDirectoryName>` under `root`; a listed name (H3-D104).
    package static func removeProfile(commonDirectory: String, adminDirectoryName: String, root: String)
    /// Step 0b: the app's matcher (3.12.2), identical (the parity test compares them on the documented keys).
    package static func matches(_ pattern: String, key: String, caseInsensitiveSubsection: Bool) -> Bool
    /// The same pure functions as the app's `HostGitProfile` (3.12.4); third review: the replay takes the call's verb
    /// and arguments, so a rename renames the subsection; step 0b: a `nil` value is a valueless entry.
    package static func replayArguments(before: [(key: String, value: String?)], after: [(key: String, value: String?)],
                                        verb: String, arguments: [String], configFile: String) -> [[String]]
    package static func fixedPointer(_ content: [UInt8], profileCommonDirectory: String, commonDirectory: String) -> [UInt8]?
    /// Third review: the SDK's copies of `HostGitProfile.applyReplay` and `fixUpWorktree`, by descriptor writes
    /// (3.12.4, 3.12.7). False when the replay gave up or there was nothing to fix. `commonIdentity` is the `lstat` of
    /// `commonDirectory` that the SDK runner took before the spawn; `applyReplay` opens `commonDirectory` with
    /// `O_DIRECTORY | O_NOFOLLOW`, and a descriptor whose identity differs from `commonIdentity` gives up before
    /// anything is installed (no quarantine in the SDK: the replay is not installed and one line is logged).
    package static func applyReplay(
        arguments: [[String]], commonDirectory: String, commonIdentity: (device: UInt64, inode: UInt64),
        gitExecutable: String, scratchRoot: String
    ) async -> Bool
    package static func fixUpWorktree(commonDirectory: String, profileDirectory: String, path: String) -> Bool
    package static func refusedArgument(in args: [String]) -> String?
}

/// Third review (3.12.4): the SDK's copy of `HostGitWorktreeAdmin`, replacing its `worktree prune` calls and the lanes'
/// removal of an admin directory read from a `.git` file.
package enum HostGitSDKWorktreeAdmin {
    /// Step 0b: each also removes the admin directory's `S` under `profileRoot` when one is given.
    package static func prune(commonDirectory: String, path: String, profileRoot: String?) throws -> Bool
    package static func removeAdminDirectory(commonDirectory: String, named name: String, profileRoot: String?) throws
    /// Step 0b (3.12.4): `LaneWorktree.pointAdmin`'s write of `<C>/worktrees/<name>/gitdir`, by descriptors, only into a direct
    /// child of the `worktrees` folder of a common directory that passes the structural rule and step 5a; false when refused.
    package static func writeGitdir(commonDirectory: String, named name: String, pointingAt dotGit: String) -> Bool
    /// H3-D100 (signatures from the dispatch check, H3-D107): `LaneWorktree`'s `locked` files. The caller derives
    /// `commonDirectory` and `name` from the admin directory a lane's `.git` names, lexically, as for `writeGitdir`. Both act only
    /// when `name` is one component, `commonDirectory` passes the structural rule and step 5a, and `<C>/worktrees/<name>` is a
    /// registry entry of it (its `commondir` names `commonDirectory`, as `LaneWorktree.isRegistryEntry` checks), every directory
    /// opened by descriptor. `createLockedFile` creates `locked` holding `contents` (`O_CREAT | O_EXCL | O_NOFOLLOW`); false
    /// when refused or when `locked` exists.
    package static func createLockedFile(commonDirectory: String, named name: String, contents: Data) -> Bool
    /// Removes `locked` only when it is a regular file (`fstatat` without following, then `unlinkat` without `AT_REMOVEDIR`,
    /// relative to the entry's descriptor), never a directory or a link called `locked`; true when it was removed or absent.
    package static func removeLockedFile(commonDirectory: String, named name: String) -> Bool
}
```
The SDK runner's `pointAtExecutable` uses `filteredSearchPath` (no empty or relative entries resolved against `cwd`), and it probes
the version the same way as the app (a `package` cache keyed by file identity inside `HostGitHardening.swift`, with the same
Apple-shim resolution; an unknown version is logged, not refused). In `DEBUG` builds `prepare` appends `file` to
`GIT_ALLOW_PROTOCOL` when `testLocalTransport` is set, or when the call's own `callerEnvironment` holds
`HYDRANGEA_HOSTGIT_TEST_LOCAL_TRANSPORT=1`; it never reads the process environment for it (S8; second critic, S3).

**PROPOSED, not built:** `public static var recordedCommonDirectories: (@Sendable () -> Set<String>)?` on
`HydrangeaCore.GitRunner`, a seam like the existing `searchEnvironmentAugmenter`, through which the app would hand the SDK its
recorded set so the SDK could apply the strict form of 3.5.1 step 4. It needs the owner's agreement to a new `public` SDK
declaration; section 3.5.3 explains why the structural form suffices without it.

### 4.3 Declared differences between the two copies

The parity test (part F) runs the same commands through both public runners against a fake `git` (a shell script named `git` in a
temporary directory that records its argv and environment; both runners accept an absolute `executable`) and asserts that the
fixed pins, the hook switches, the verb flags and the locked environment are identical, except exactly these:

| Item | App | SDK | Why |
|---|---|---|---|
| `GIT_ALLOW_PROTOCOL` | `https:ssh:http` (+ `file` per 3.7) | empty (+ `file` for a bundle) | the SDK never contacts a remote |
| credential helpers, `GIT_SSH_COMMAND`, signing values, LFS filter values | from the user-program snapshot (3.6.5); for an exempt location (owner answer e7, 3.6.6) rows c1, c2, d1 and d2 and the snapshot's `GIT_SSH_COMMAND` are left out | git's defaults, helpers reset to none, LFS commands empty with `required=false`; no exemption | the SDK has no snapshot; its commits pass `--no-gpg-sign` or `commit.gpgsign=false` (part E) |
| recorded common directories | yes (3.5.1 step 4) | structural form only (3.5.3) | no SDK access to the app's records without a `public` seam |
| link-free walk (3.5.1 step 3) | no link below an agent-writable root; the walk stops at the outermost root | no link at the work tree or between it and `cwd`; links above the work tree followed | the SDK has no agent-writable roots (3.5.3) |
| after-call identity check, quarantine, K0 | yes | no | the SDK has no notices or quarantine; K0 wraps the app's commit paths, which call the SDK only for `stageAll` |
| PATH filter | agent-writable roots from the trust snapshot | relative and empty entries dropped, and absolute entries inside the call's own work tree dropped | the SDK has no trust snapshot |
| caller `GIT_CONFIG_COUNT` re-emission, LFS push step | yes | no | app-only features |
| the app-owned profile (3.12) | `S` under `<dataRoot>/host-git`; the user's data keys with the provenance rule; e7 keys for exempt locations | `S` under the root of 3.12.7; the user's data keys without a provenance rule (data only); no e7 | the SDK has no trust snapshot and no exemption |
| pass-through executables | by resolved file name | by resolved file name | none (the parity test runs a fake named `git` and one named `fake-git-x`) |
| the guards of the profile's after-steps (third review) | the after-call identity check of 3.5.4 first, then the replay's and fix-up's descriptor checks | the descriptor checks only, with `applyReplay` comparing the descriptor of `C` with an `lstat` of `C` that the SDK runner took before the spawn (3.12.7) | the SDK has no after-call identity check and no quarantine; every SDK write into a git directory is relative to a descriptor whose identity was compared, so a swap makes it give up and log one line |
| the replay journal and the fix-up at launch (third review, S4) | yes | no: a lost SDK replay fails its operation, which retries | the SDK has no launch hook of its own |
| step 5a, the verbs refused in the profile, row g, `GIT_OBJECT_DIRECTORY`, `GIT_NO_LAZY_FETCH`, the escaped and read-back `S/config`, `S/HEAD` as a link; from step 0b one `S` per git directory with `config.worktree-carried`, valueless entries written as bare names, `core.bare = true` for a bare location, the key matcher and lists, `config`'s read forms as the only inert ones | identical | identical | none; the parity test compares them |
| the `commit` pre-check and `--allow-empty` (step 0b) | yes | not applicable: the SDK spawns no `commit` (C); its `refusedArgument` refuses every `commit` form but `--allow-empty` ones, so a future SDK commit fails closed until it gets the pre-check | the SDK commits only through `commit-tree` |

## 5. Landings and parts

### 5.1 Order

1. H1-0 has landed (`0dbe9eb6d`, `d8425c3b9`, with the relocation fix `005d82678`, 2026-11-16).
2. Step 0 (done, 2026-11-16; its facts are in 5.3 and throughout this revision), the owner's answers to questions h and i (8.3, both option a, 2026-11-16), step 0b
   (done, 2026-11-16; 5.3, and this plan revised after it), and the freeze of landing 1, option R's parts (with R6 and R8), the e7
   exemption and the test seams included, which begins by re-reading every edit region at the dispatch commit (S0-7, 5.9) and, from
   the dispatch check, writes every new declaration of section 4 as compiling stubs, committed before wave 1 (wave 0 of 5.9;
   H3-D102). It is dispatched after the unrelated change P1 is committed.
3. Landing 1's parts in the waves of section 5.9, as slots free up, none waiting for another part's declarations; `AppStore.swift`'s
   one writer (part J) last.
4. Integration, adversarial review (section 5.9's review angles), fix rounds, the owner's drills of landing 1 (6.3: O0 to O31, the
   step-0 drills folded in, the third review's O23 to O26, and step 0b's O27 to O31 for Apple's git).
5. H2 (its own plan).
6. Landing 2 with the rest of H1: part N only (5.5); its drill. (Under alternative b or c of question h: freeze, part K, then L, M,
   N, O, as first written; not chosen: owner, 2026-11-16.)
7. H3-1, the per-project approval sheet (owner answer a; about 2.5 engineer-days; its own plan), then tenancy T5a, vault V4, T5b.

A part owns only the regions listed; no line belongs to two parts. Each region names its function; line numbers are those of
`005d82678` (2026-11-16) and are re-read at dispatch. **One writer of `Sources/NucleicCore/AppStore.swift` per landing: part J in
landing 1, which works last (5.9); in landing 2 no part edits it.** Every test is Swift Testing, uses temporary directories and injected seams, waits on conditions
with deadlines rather than sleeps, and needs no container runtime. Tests that run real git use a throwaway repository under a
fresh temporary directory and marker programs that only append a word to a file in it; fake-git and marker tests are
`#if !os(Windows)`. No test name, fixture or log line holds a token, key or login value; tests that check redaction use an obvious
placeholder such as `VALUE-MARKER-1`. POSIX calls (`lstat`, `realpath`, `stat` times) sit behind `#if !os(Windows)` with
Foundation attribute fallbacks.

### 5.2 What landing 1 closes

**After step 0 (this revision).** Every chain of section 2, by git version: what landing 1 as the owner decided it (pins, rules,
option R's read scopes, K0) actually closes once step 0's facts are counted, and what landing 1 closes with the app-owned profile
for every call (question h, answered a). "≤2.53" covers Apple's git if it is still older than 2.54 (not established, 3.4);
"≥2.54" covers Homebrew's, Git for Windows, current Linux distributions, and Apple's if it is newer.

| Chain | Landing 1 as decided, git ≤2.53 | Landing 1 as decided, git ≥2.54 (step 0) | Landing 1 with the profile, every version |
|---|---|---|---|
| 1 turn-end fsmonitor | closed (a1) | closed (a1) | closed |
| 2 turn-end clean filter | closed (R) | closed (R) | closed |
| 3 nvrsion per-edit commit | partly: hooks, trailer, signing, `core.worktree`, K0 closed; filters, `lfs.extension.*` open | as ≤2.53, and **configured hooks run** (2.54.x refused hook-firing calls, so nvrsion stopped; 2.55+ the decoy defeats pin b) | closed except the pre-land hook (by design) and 3.5.4's swaps (detected); chain 23's `commit` form is closed by `--allow-empty` after the runner's pre-check (3.12.4; step 0b found the per-edit commit's pathspec form open under the first closure) |
| 4 snapshots | partly: hooks closed; filters, `lfs.extension.*` open | as ≤2.53, and **configured hooks run** on 2.55+; on 2.54.x snapshots stopped (item 6) | closed except 3.5.4's swaps (not detected for SDK calls, G5) |
| 5 lock reconcile | closed (a1, R) | **configured `post-index-change` hook runs** for porcelain diffs outside R's scopes; inside R's scopes closed | closed |
| 6 autoship | partly: hooks, transport, signing, K0 closed; filters, merge drivers, `merge-tree` (24), cookie writes (14) open | as ≤2.53, and **configured hooks run** on 2.55+; refused on 2.54.x | closed except 3.5.4's swaps (detected); chain 23 through `stash push` with a gitlink is closed by the refusal (question i, answered a, M14) |
| 7 F2 | closed | closed | closed |
| 8, 9, 11, 13, 15 to 18 | closed | closed | closed |
| 10 `core.worktree` / work-tree swap | `core.worktree` closed; swap detected | same | same (swap: G5) |
| 12 configured hooks | not applicable (they do not exist) | **open**: refusal on 2.54.x, defeated pin on 2.55+ | closed |
| 14 URL-scoped cookie file, client key, CA file | open (L2, race) | open; also from an "inert" `rev-parse <revision>`'s lazy fetch in a partial clone (third review) | closed: profiled calls never read the repository's `http.*` keys; inert queries read no object (step 0b, V: no request to a promisor), and get `GIT_NO_LAZY_FETCH=1`, honoured from 2.39.4 and 2.45.0 |
| 19 refs follow `commondir` | open (data, detected) | open | open (data, detected; G3) |
| 20 `lfs.extension.*` | turn-end reads closed (R); writes open | same | closed |
| 21 `lfs.customtransfer.*` in the push step | closed (R5) | closed | closed |
| 22 index entry outside the work tree | closed (K0) | closed | closed (K0, with the corrected parser order) |
| 23 submodule child of `commit` and `stash push` | default closed (a17); per-name override open | same | default closed; the form in `<C>/config` closed (not carried); the form in `.gitmodules`: closed for `commit` (`--allow-empty` after the runner's pre-check, so git never takes the path that starts the child; step 0b, H3-D89), for `worktree remove` (only its `--force` form runs, H3-D90) and for `stash push` without a gitlink in the index; for `stash push` with one, **closed by refusal (M14), as the owner decided in question i (option a, 2026-11-16)** |
| 24 `merge-tree` merge drivers | open (L2, race) | refused on 2.54.x/unknown; open on 2.55+ | closed |
| 25 a "read" fires `post-index-change` | not applicable | **open** outside R's scopes, with no user action | closed |
| 26 links among the common directory's children (writes outside; `worktree prune` deletes user folders) | open (exists today) | open | closed for links planted before a call (step 5a); no host `worktree prune` runs, and every app and SDK removal or write of an admin directory goes through descriptors (step 0b added four sites, 3.12.4); a swap during a call is detected (3.5.4) |
| 27 `worktree repair` and the fix-up write a `.git` where an agent's `gitdir` points | open (exists today, safe-move) | open | closed: no host `worktree repair`; fix-up and repair write only the app's own paths by descriptor |
| 28 the config replay writes through a linked `config` | not applicable (no replay) | not applicable | closed: copy, `config.lock` by descriptor, after the identity check |
| 29 an ignored file committed when the repository's excludes file is dropped | not applicable | not applicable | closed: copied, or the staging verbs unavailable (M11b) |
| 30 `extensions.objectStorage` (above the ceiling) | open above the ceiling | open above the ceiling | closed: `GIT_OBJECT_DIRECTORY` for every located call |
| R1 full diff programs | closed (flags, a15, R) | configured `post-index-change` hook runs for the full diff outside a scope | closed |
| R2 new chat | hooks closed; smudge filters open | **configured hooks run** (`post-checkout`, `reference-transaction`) on 2.55+ | closed (with the pointer fix-up) |
| R3 explicit ship, push, PR | as chain 6 | as chain 6 | as chain 6 |

So **what the owner was told landing 1 closes was true only on a git older than 2.54**: on a newer git, configured hooks would have
run for the per-edit commit, snapshots, autoship, new chats and every porcelain diff outside the turn-end scopes, with no user
action (chains 3, 4, 5, 6, 12, 25, R1, R2), and on 2.54.x itself those writes would have stopped instead. With the profile, the
promise ("no repository-named program runs for app git calls that need no user action; hooks never run") holds on every version,
including chain 23 through `stash push` with a gitlink (a repository with a submodule), which landing 1 as first decided did not
close either and which the owner's answer to question i (option a, 2026-11-16) closes by the refusal M14. **Step 0b** found that the
promise did not yet hold for chain 23 through nvrsion's per-edit commit, which names its paths and so skipped the nothing-staged
check, nor for `worktree remove` without `--force`, whose clean-check child can reach a submodule populated during the call; this
revision closes both (3.12.4; 8.4).

**The chains that stay open after landing 1 (with the profile and the third review's items), and why** (every git version alike):
- **19, refs follow the `commondir` file** (data, detected after the call): git's ref store ignores `GIT_COMMON_DIR`, so no variable
  or profile closes it; only admin directories the agent cannot write (G3) do.
- **10's swap form and 3.5.4's directory swaps** (the work tree, `C` or `T` renamed and replaced by a link during a call):
  confidentiality and data, detected for app calls (commit skipped, quarantine), not detected for SDK snapshots; closed by a
  descriptor-based working directory (G5) and by G3. A child of `C` swapped during a call is the same kind (step 5a sees only what was
  there before the call).
- **The pre-land hook**: runs by design (owner answer e5), labelled; moved into the container by G2.
- **F3**, the user's own tools: out of H3's reach (G4).

The table as it stood before step 0, for the record (its "configured hooks on git 2.55+ (b)" was false, chain 12):

| # | Chain | Pins and rules alone | Reason | Landing 1 as decided (with R1 to R5) |
|---|---|---|---|---|
| 1 | turn-end fsmonitor | **fully** | pin a1 beats every config file, include and `config.worktree`, and reaches a submodule's child git; the location is explicit and the walk refuses links below a root (M2), so the call runs in the right repository; a pin reads no file, so there is no window | fully |
| 2 | turn-end clean filter | **not at all** (only the fixed name `lfs` is pinned) | the driver name is the agent's choice; no pin can name it; the config check that refuses it is landing 2 | **fully**: repository config is never read for these reads (3.12) |
| 3 | nvrsion per-edit commit | **partly** | closed: traditional hooks (a2), configured hooks on git 2.55+ (b) and by refusal on 2.54.x, the trailer command (part H), signing as the user (d1, d2), `core.worktree`, an index entry outside the work tree (K0). Open: clean filters and `lfs.extension.*` on `add -A` (agent-chosen names), the submodule child of a commit with nothing to commit when `submodule.<name>.ignore=none` (chain 23), configured hooks for events added after 2.56, the pre-land hook (by design), the ref redirection of 3.5.4 (data only), and a work-tree rename-and-link in the window (files outside the work tree copied into objects; detected, the commit skipped) | partly (option R covers reads only) |
| 4 | snapshots | **partly** | closed: fsmonitor, `post-index-change` and `reference-transaction` hooks (a2, b), `core.worktree`; the scratch index is tree-seeded, so chain 22 does not reach it. Open: clean filters and `lfs.extension.*` on `add -A` and `write-tree`, the ref redirection (data), and a work-tree rename-and-link in the window (files outside the work tree copied into the snapshot; not detected, because the SDK runner has no after-call check) | partly |
| 5 | lock reconcile | **partly** | closed: fsmonitor. Open: clean filters on the worktree diffs | **fully** (3.12) |
| 6 | autoship | **partly** | closed: every hook, the transport programs (helpers, ssh, askpass, `uploadpack`/`receivepack`, local remotes, `ext::`), the signing programs and data, submodule recursion in fetch and push, an index entry outside the work tree (K0). Open: clean and smudge filters, merge drivers, `lfs.extension.*`, `lfs.customtransfer.*` in the LFS step, URL-scoped cookie writes (a file overwrite, not a program), the ref redirection (data), a work-tree rename-and-link in the window (files outside the work tree copied into objects; detected, the commit skipped), and merge drivers in `merge-tree` (launch recovery `GitOperationJournal.landed`, stash prediction; chain 24) | partly; part R5 closes the LFS step's custom transfer (chain 21) |
| 7 | F2, scratch mounts | **fully** | no mount source is read from a file or reachable by a link; selected roots cannot be renamed by any container between the `realpath` check and the share (3.8) | fully |

(Before step 0 the plan said landing 1 also closes chains 8, 9, 11 to 13, 15 to 18 and 22, and not 14, 19, 24, chain 20 on the
writes, chain 23's override or chain 10's swap. With the profile, landing 1 closes every chain of section 2 except 19 (data),
chain 10's swap (confidentiality, detected for app calls), and the pre-land hook, which runs by
design (chain 23 through `stash push` with a gitlink is closed by the refusal, question i, answered a); the first new table above is authoritative.)

### 5.3 Landing 1 parts

**Step 0 (supervisor, 0.5 day, read-only): done on 2026-11-16.** Its results, by fact: S0-1 confirmed (24 events at v2.56.0;
`master` adds `receive-report`); S0-2 not re-done beyond 3.6.1's table (the submodule probe on 2.39.5 was inconclusive; drill O4);
S0-3 superseded by the carried-key list of 3.12.2; S0-4 found materialisation and safe-move (3.2, now covered); S0-5 none; S0-6
corrected (below, the seams); S0-7 every region where 5.3 says (the three commits touched none); S0-8 true; S0-9 true. Beyond its
list it found the six contradictions of the status note and the test survey priced under "The test seams" below. It established
these facts before any part was written, as listed when it was dispatched:
- **S0-1.** Re-read githooks(5) at v2.56.0 and freeze the event list (3.4). Needed by C, E and F.
- **S0-2.** Re-read git's documentation at v2.56.0 for any further place where git starts a child git inside a submodule (3.6.1's
  table). Needed by C and E.
- **S0-3.** Freeze option R's data-key list (`copiedKeys`, 3.12.2) and the remote URL keys (`remoteDataKeys`). Needed by R1 and R4.
- **S0-4.** **List every app-runner call that runs in a directory inside an agent-writable root before its project is recorded**
  (launch recovery, project creation, clone into control, convert, first-session initialisation, materialisations, safe-move's
  `worktree repair` at a new root) and confirm that each is under `HostGitTrust.$pending`, is the read probe of 3.5.1 step 7, or runs
  outside every agent-writable root (second critic, M6). Needed by B, D and J.
- **S0-5.** List any test whose local-remote git runs in a `Task.detached` body (3.7). Needed by D and E.
- **S0-6.** List the existing tests that use local bare remotes or hooks, by file and `@Suite` line (found on 2026-11-16: in
  `Tests/NucleicCoreTests`, `GitTestSupport.swift` (`addBareRemote`, lines 89-100), `WorktreeManagerTests`, `PullRequestFlowTests`,
  `ProjectClonerTests`, `ResuscitationLoopbackTests`, `GitHubPublishGateTests`, `PeerTransferChannelTests`,
  `HydrangeaMaterializationMacVerticalSliceTests`, and the hook in `NvrsionPromotionSafetyTests.swift:397`; in `hydrangea/Tests`, the
  lane tests under `HydrangeaNodeTests` and `HydrangeaCoreTests`' materialisation, snapshot-restore, lock-fence and service suites),
  and say for each listed file whether another part already owns it; such a file gets its trait from its owner, not from D or E
  (as `NvrsionPromotionSafetyTests.swift` does from H). Needed by D, E and H.
- **S0-7.** Re-read every region of 5.3 and 5.4 at the dispatch commit (functions are the authority; this revision re-read them at
  `005d82678`, section 5.9's last table). Needed by every part.
- **S0-8.** Confirm that nothing in the tree sets `Project.sandbox` back to `nil` (the e7 exemption rests on it, 3.6.6; true at
  `005d82678`: the settings sheet stores a `sandbox` on every save). Needed by A.
- **S0-9.** Confirm that no new test file name of landing 1 already exists in its test target (at `005d82678` none does;
  `hydrangea/Tests/HydrangeaCoreTests/HydrangeaHostGitCapTests.swift` exists and is a different name). Needed by every part with
  new test files.

**Step 0b (supervisor, 0.25 day, read-only; this revision): done on 2026-11-16**, at `8518b99e8`, with git 2.39.5 and 2.56.1 built
from source (with http, so a partial clone's lazy fetch could be probed) and the image's 2.47.3. Its results, by fact: **S0-10**
confirmed with two omissions (`branch -d|-D`; `checkout`'s guess that creates a tracking branch), now on the list (3.12.4), and one
false sentence (no `git config` set form exists; 3.3); **S0-11** confirmed (no request to a promisor from any inert form; `config
--blob` reads an object, so `config` is inert only in its read forms; `GIT_NO_LAZY_FETCH` is honoured from 2.39.4, not only 2.45);
**S0-12** confirmed; **S0-13** confirmed and settled the open question (`worktree remove`'s child keeps `GIT_COMMON_DIR`; `move` needs
no fix-up); **S0-14** contradicted the lists in form (many documented keys in neither list, its count withdrawn by H3-D108; the `*` notation, the honest-result keys,
the fsck keys; 3.12.2); **S0-15** confirmed the main `HEAD` writes, the parser's escapes and the prune and repair calls, contradicted
chain 23's closure for `commit` (nvrsion's pathspec commit; 3.12.4), and found four more by-path removals or writes of admin
directories (3.12.4). Beyond its list, at the freeze's request: one `S` per common directory mixed the worktrees' own keys (3.12.2), a
valueless key read back `false` (3.12.2), a bare location ran as a non-bare repository (3.12.2); `GIT_OBJECT_DIRECTORY` with a local
push and alternates, a partial clone's lazy fetch through `S`, every pin and variable on 2.39.5 and 2.56.1, and reftable's branch
guards held (3.6.1, 3.6.4, 3.12.2, 3.12.5); and the regions of 5.9 are where it says, with `AppStore.swift` about 18 lines later
because of other workers' uncommitted edits (S0-7 repeats at dispatch, 5.9). Five checks need Apple's git: drills O27 to O31 (6.3).
It was dispatched with this list, before the freeze, from git's source at v2.39.5 and v2.56.0 and the tree at dispatch:
- **S0-10.** Re-confirm the app's config-writing calls of 3.12.4 (the list the replay must cover) and that no other call writes
  config. Needed by R6.
- **S0-11.** Read `builtin/rev-parse.c`, `builtin/config.c`, `builtin/worktree.c` (`list`) and `builtin/remote.c` (show, `get-url`)
  for any call into the hook or run-command machinery or any index write (the inert queries of 3.3). Needed by C.
- **S0-12.** Confirm in `builtin/diff.c` that only a work-tree comparison refreshes the index (3.3's table). Needed by C, R4.
- **S0-13.** Read `builtin/worktree.c` for `add` (the `config.worktree` copy), `repair`, `move` and `remove` (whether the child
  `status` keeps `GIT_COMMON_DIR`), at both tags. Needed by R6, R8.
- **S0-14.** List every `git config` key documented at v2.56.0 against `HostGitProfileKeys.carried` and `neverCarried` (3.12.2),
  and record each key that is neither, with its reason; that list becomes `HostGitProfileKeys.irrelevant`, which
  `everyDocumentedKeyIsClassified` checks (third review). Needed by R1, R6, R8.
- **S0-15** (third review). Read `worktree.c` and `refs.c` at both tags for every place git writes the main worktree's `HEAD` from
  another worktree (this pass found `branch -m`), and confirm that no verb the app runs does; read `builtin/stash.c` and
  `builtin/commit.c` for the submodule child's trigger (chain 23); read `config.c`'s parser for the escapes inside a quoted value
  (3.12.2); list the app's and the SDK's `worktree prune` and `repair` calls and every direct removal of an admin directory by path
  (3.12.4). Needed by R1, R6, R7, R8, C.

**The test seams** (step 0's test survey; designed once, each assigned to one part, priced in 5.7):

| Seam | What step 0 found | The seam | Part | Size |
|---|---|---|---|---|
| T1 control-base fixtures | `GitTestRepo(controlled: true)` (110 constructions in 21 files) runs `config`, `add` and `commit` through the app runner in `~/.nucleic/control/nucleic-tests-<uuid>/repo` before any store records it; the control base is agent-writable, so 3.5.1 refuses every one | `HostGitTrust.$testTrustedPrefixes` (`DEBUG`, 4.1) and the trait `.hostGitTestTrust` in `Support.swift`, added to the `@Suite` line of the 21 files (by D, or by the part that owns a file); nothing else about the rule changes in those tests | D | 0.5 |
| T2 non-git executables | about 43 tests in 10 files run `sleep`, `sh`, `echo`, `pgrep`, `tee`, `tail`, `flock`, `ssh-keygen` through the runners; five boundary tests assert `maxArguments` | the pass-through rule of 3.1 step 2 (no per-test change); the five `SpawnArgumentLimitTests` rewritten to name `maxArguments` and `maxSpawnArguments`; `productRunnersAreGitOrGh` | D (app), E (SDK) | 0.25 + 0.25 |
| T3 fake-git shims | 6 files; three dispatch on `$1`, one sleeps on every call | none: their names are not `git`, so they are pass-through; the parity test (F) runs a fake named `git` for the hardened path | — | 0 |
| T4 local remotes | the plan's list missed `AutoshipPushTests`, `TransferGitTests` (app), `RootLaneMarkerTests`, `ProjectConvergenceFollowerTests`, `TransferRepositoryTests` (SDK), and wrongly listed `GitHubPublishGateTests` (no git) | `.localGitTransport` on the corrected list; in hydrangea one 15-line `LocalGitTransportTrait` per test target that needs it (`HydrangeaCoreTests`, `HydrangeaNodeTests`, `HydrangeaConvergenceTests`, `HydrangeaTransferTests`), because a trait in one test target is not visible in another | D (app), E (SDK) | 0.25 (SDK targets) |
| T5 repository-local signing | `WorktreeManagerTests.integrateFiresOnSignedWhenCommitIsSigned` (611-655) sets repository signing keys; under d1/d2 the commit is unsigned and the test returns early, passing silently | the test runs inside `HostGitTrust.$override` with its repository recorded as a never-sandboxed project, so e7 keeps the repository's signing; its `return` becomes `#expect` | D | 0.25 |
| T6 repository filters in SDK tests | two SDK tests install a repository-local clean filter on purpose (3.12.7) | `HostGitHardening.$testCarriesRepositoryFilters` (`DEBUG`, 4.2, in E's file), set inside those two tests (`HydrangeaSnapshotRestoreTests` 4612-4628, `HydrangeaServiceTests.installUnstableWorkingTree` 1525-1534) by E; R8's builder honours it | E | 0.25 |

The step-0 survey's other kinds need nothing: the hook test (H's), the LFS and filter tests with no driver, the credential tests
(argv only), and no test runs local-remote git in a `Task.detached` body.

**Part A: shared types (1.0 day after step 0b; 0.75 before).** Starts in wave 1, after the freeze; its declarations are already
compiled by wave 0 (H3-D102), so no other part waits for it. The
0.25 added in this revision is the bounded resolution in `HostGitTrustSnapshot.make` (M2), `workTreeIdentity` (M3), the
fail-closed hook policy (S1) and the task-local test override (S3), with their tests.

| File | Region |
|---|---|
| `Sources/NucleicCore/Git/HostGitTypes.swift` | new file: section 4.1's first block |
| `Tests/NucleicCoreTests/HostGitTypesTests.swift` | new file |

Consumes `Project`, `SessionFileOpen.Identity`. Provides every shared type. Tests: `versionParsesAppleHomebrewWindowsAndLinux`
(proves the four output shapes and that garbage gives nil); `hookPolicyByVersion` (2.53 `.none`, 2.54.3 `.perNameOnly`, 2.55.0 and
2.57.0 `.pinEventSwitches`, nil `.pinEventSwitches`; nothing is refused by version, H3-D54; as first written, 2.54.3 and nil
expected a refusal, S1); `ceilingComparesMinorOnly` (2.56.9 within, 2.57.0 above); `trustSnapshotFromProjects` (sandboxed and
unsandboxed projects, `effectiveSandbox != nil`, the control base, the sessions root, canonical paths); `snapshotDropsLinkedControlRoot`
(a Control project folder replaced by a link inside a test control base is in neither set; M2); `snapshotFollowsLinksAboveRoots`
(a project path reached through a link above every root is resolved in full); `nestedRootDetection`;
`spawnPolicyTaskLocalAndDebugOverride` (two concurrent tasks, one inside the override and one outside, see different policies: S3);
`workTreeIdentityIsLstat`. **Step 0b adds 0.25** (part A is 1.0): `HostGitKeyValue.value` becomes `String?` and
`HostGitConfigChange.values` `[String?]` (H3-D88), which every consumer compiles against from wave 0's compile (H3-D102); test
`keyValueKeepsValuelessDistinctFromEmpty`. The dispatch check adds the field `HostGitAfterCall.removedAdminDirectoryName` (4.1;
H3-D104), which wave 0 writes and A carries; no size. `HostGitRefusal.description` gives the texts of 3.10's table of refusal
texts, with the checked form of `flag` and `argument` (H3-D119; inside A's size). `errorDescription` is `description`, already
written in wave 0 (H3-D122), and A's tests pin both: `error.localizedDescription == description` for every case, and `description`
matching the table; test `refusalTextsNameNoPathHashOrValue` (every
case, with a `flag` and an `argument` holding a path and a newline: the text matches the table, and neither the path nor any hash
appears).

**A's share of e7** (owner answer e7; 0.25 of e7's 0.5, written by A's writer in A's files, counted in the e7 row of 5.7):
`exemptCommonDirectories` and `keepsRepositoryPrograms(commonDirectory:)` on `HostGitTrustSnapshot`, computed in `make` and
`merging(projects:)` as 3.6.6 says, and `keepsRepositoryPrograms` on `HostGitSpawnRequest`. Tests: `exemptionEndsWhenSandboxStored`;
`exemptSetExcludesControlAndNestedProjects` (a Control project, a project with a stored disabled `sandbox`, a never-sandboxed
project nested in a sandboxed project's root, and two projects sharing one root of which one is sandboxed: none exempt).

**Part B: location and trust (3.0 days; 2.75 before the third review).** This revision adds 1.25: the link-free walk and its stop at the outermost root (M2,
0.5), the work tree's identity in the after-call check (M3, 0.25), the pending scope and the read-class `noRepository` result (M6,
0.25), and the per-owner union, the task-local override and the quarantine set (S3, S6, 0.25).

| File | Region |
|---|---|
| `Sources/NucleicCore/Git/HostGitTrust.swift` | new file |
| `Sources/NucleicCore/Git/HostGitLocationResolver.swift` | new file |
| `Tests/NucleicCoreTests/HostGitLocationResolverTests.swift` | new file |

Consumes part A, `SessionFileOpen.readRegularFile(_:limit:)`, `GitWorktreeManager.canonical`. Provides `HostGitTrust` and
`HostGitLocationResolver` (4.1). Tests (fixtures made by a real `git worktree add` in a temporary directory, with the temporary
directory registered as an agent-writable root through an injected snapshot): `linkedWorktreeResolvesToRecordedCommonDir`;
`mainCheckoutResolves`; `foreignPointerRefused` (a `.git` file naming another repository's admin directory: refused, proves step 4's
recorded set); `pointerToPlainDirectoryRefused`; `commondirInMainGitDirRefused`; `commondirMismatchRefused`;
`backLinkMismatchRefused`; `dotGitLinkRefused`; `dotGitFifoRefusedWithoutBlocking` (a watchdog fails the test after 10 seconds);
`adminDirectoryLinkRefused`; `noRepositoryInsideRootRefused`; `bareOutsideRootsAccepted`; `outsideRootsUsesStructuralRule`;
`explicitGitDirArgumentIsChecked` (the reclaim `rev-parse --git-dir` form); `subdirectoryWalksUp`; `ceilingDirectoriesIgnored`;
`changeDetectedAfterCommondirRewrite` and `changeDetectedAfterCommonDirReplacedByLink` (prove 3.5.4's detection);
`unsupportedLayoutForSandboxedProject`; `trustMergeUnionsLaunchRecoveryProjects`. Added for the second critic's items:
`worktreeReplacedByLinkBeforeCallRefused` (the work tree renamed away and a link to another real repository put in its place:
refused, and the other repository is untouched; M2); `intermediateDirectoryLinkRefused` (the worktree base replaced by a link);
`controlProjectRootLinkRefused` (through the snapshot); `linkAboveRootFollowed` (a `cwd` given through a link above the root, as
`/var` is on macOS, resolves); `walkStopsAtOutermostAgentRoot` (a project root's `.git` removed with a repository above it:
`unsupportedLayout`, and nothing runs in the repository above); `changeDetectedAfterWorkTreeReplacedByLink` (M3);
`pendingScopeAcceptsItsRootAndItsWorktreesOnly` (renamed by step 0's revision, H3-D60: inside the scope `<root>/.git` and a linked
worktree whose pointers name it are accepted; a forged admin directory under it and another root
are refused; outside the scope both are refused; earlier wording, kept: inside the scope `<root>/.git` is accepted; a subdirectory, a worktree of it and another root
are not; outside the scope it is refused; M6); `noRepositoryReadReturnsFailedResult` (status 128 and git's text, nothing
spawned); `unionKeepsEveryLiveOwner` and `deallocatedOwnerDropsOut` (S3); `overrideWinsOverUnion`; `quarantineSetIsPerRepository`.
`HostGitQuarantine` is a lock-protected set of `HostGitProfile.repositoryKey` values (16 hex digits) and logs nothing (H3-D118);
its test uses two keys that share their first 8 digits and expects them kept apart.
**Third review (+0.25):** step 5a (`checkCommonDirectoryChildren`, the children's identities in `HostGitLocationIdentity` and in
`change(after:since:)`) and `linkFreePath`. Tests `childLinkOfCommonDirRefused` (each of the twelve children as a link, and as a
FIFO: refused `linkBelowRoot`, nothing spawned; the first critic placed it in A, but the resolver is B's),
`childReplacedDuringCallDetected` (`commonChildIdentity`), `linkFreePathRefusesALinkBelowARoot`.

**Part C: the rule (4.25 days after step 0b; 4.0 before it; 3.75 before the third review).** This revision adds 0.5: pins a15 to a17 and the submodule flags with their behaviour tests (M1,
0.25), `merge-tree` and the flag rule in the verb classes (M5), the Apple-shim resolution and the fail-closed version (S1, 0.25), and
the `git-lfs` rewrite in row d3 (S4). **Step 0's revision adds 0.25**: `inertQueryVerbs` and `profileKind(of:hasLocation:)` (3.3),
`HostGitExecutableKind` and the pass-through rule (3.1 step 2), `HostGitHookPolicy` without a refusal and the probe's timeout (3.4),
and the profile's environment in `prepare` (3.12.3: `GIT_COMMON_DIR=<S>`, `GIT_CONFIG_NOSYSTEM`, `GIT_CONFIG_GLOBAL`, the
no-location global). Its test changes: `hookFiringVerbRefusedOn254ReadAllowed` becomes `nothingRefusedByVersion`;
`configHooksSwitchedOffOnNewGit` becomes `eventPinIsSecondLineOnly` (on a git of 2.55 or later, records that the decoy defeats pin b
in the plain location, so a git change is noticed); new `profileKindTable` (every verb of 3.3), `profileEnvironmentSetForAppOwned`,
`inertQueriesRunNothingWithHostileConfig` (real git, the hostile repository of 3.12.5), `passThroughExecutableKind`. **The third
review adds 0.25**: `inertRevParseArguments` and `rev-parse`'s split in `profileKind`, `stagingVerbs` and row g in `prepare`,
`GIT_OBJECT_DIRECTORY` and `GIT_NO_LAZY_FETCH` in the environment. Tests `revParseWithRevisionIsProfiled` (every `rev-parse` form
the app uses, from 3.3's list), `requiredMarkerOnlyOnStagingVerbs` (pure: row g for each staging verb and for no other),
`objectDirectoryLockedForLocatedCalls`, `noLazyFetchSetForInertQueriesOnly`, `objectStorageExtensionIgnored` (real git when the test
machine's git knows `extensions.objectStorage`, else recorded as skipped). **Step 0b adds 0.25** (part C is 4.25): `config` inert
only in its read forms in `profileKind` (H3-D96), and a user entry with no value passed as `-c <key>` in rows c2, d1 to d3 and e
(H3-D88), in `prepare` and in `HostGitUserProgramCache.parse`. Tests `configReadFormsOnlyAreInert` (every form of 3.3's row,
`--blob`, `--edit` and a set form profiled), `valuelessUserValuePassedAsBareKey`.

| File | Region |
|---|---|
| `Sources/NucleicCore/Git/HostGitHardening.swift` | new file |
| `Sources/NucleicCore/Git/HostGitExecutables.swift` | new file |
| `Sources/NucleicCore/Git/HostGitUserPrograms.swift` | new file |
| `Sources/NucleicCore/Git/HostGitNotices.swift` | new file |
| `Tests/NucleicCoreTests/HostGitHardeningTests.swift`, `HostGitHardeningGitBehaviourTests.swift`, `HostGitExecutablesTests.swift`, `HostGitUserProgramsTests.swift`, `HostGitNoticesTests.swift` | new files |

Consumes part A, `GitCredentialPolicy.subcommand(of:)`. Provides the third block of 4.1. Must not touch `GitRunner.swift`.

The test names below are the decided ones (dispatch check: the lists as first written named tests from before "nothing is refused
by version", H3-D54, which are replaced as the revision notes above say). Pure tests: `prefixPinsEveryFixedKeyOnceInOrder` (the
exact list and order of 3.6.1); `hookSwitchesOnlyFrom255`; `nothingRefusedByVersion` (2.54.x, 2.55 and later, and an unknown
version: no verb is refused, row b emitted as `HostGitHookPolicy` says; replaces `hookFiringVerbRefusedOn254ReadAllowed`);
`profileKindTable` (every verb of 3.3, `version` `.noLocation`, H3-D111); `verbClassTable` (every verb of 3.3, and an unknown verb is hook-firing);
`verbFlagsInsertedAfterVerbBeforeDoubleDash`; `noSubmoduleFlagOnNoIndex`; `noPackFlagsForBundleSource`;
`helperOrderIsResetUserThenCaller`; `callerConfigCountKeysReemittedInOrder`; `spliceFlagsComeAfterPins`;
`lockedEnvironmentBeatsCallerAndInherited`; `inheritedDenyListRemoved`; `locationEnvironmentSetOrRemoved`;
`sshCommandPrecedence`; `fileTransportOnlyForBundleOrPolicy`; `lfsPinsUserLocalOrEmpty`; `signingDataPinnedToUserOrOff`;
`emptyAliasPinsForHelpersAndLfs`; `unsetEnvVarsPinnedOnEveryPlatform`; `ghGetsCountPinsAfterCallerEntries`;
`prefixNeverExceedsMaxPrefixCount` (with a snapshot at every cap).

Behaviour tests (real git; each asserts that the marker did **not** run and that git still succeeded):
`fsmonitorPinnedForStatusLsFilesDiff`; `hooksPinnedForCommitWorktreeAddUpdateRef`; `eventPinIsSecondLineOnly` (replaces
`configHooksSwitchedOffOnNewGit`; runs only when a git of 2.55 or later is found on the test machine, otherwise records that it was
skipped; records that the decoy defeats pin b in the plain location, so a git change is noticed);
`inertQueriesRunNothingWithHostileConfig`;
`externalDiffAndTextconvPinnedForDiffLogShow`; `askpassAndRepositoryHelpersPinnedForCredentialFill`;
`callerConfigCountHelperSurvivesReset` (a caller `GIT_CONFIG_COUNT` helper still answers `credential fill` after the reset, and a
global helper in a fake `HOME` is asked first: proves M4 and today's order); `showSignaturePinnedForLogOnSignedCommit`;
`signingDataKeysDoNotSign` (repository `commit.gpgsign=true`, `gpg.format=ssh` and a signing key give an unsigned commit, and a
marker `gpg.ssh.program` does not run); `uploadPackAndReceivePackPinnedForLocalRemote` (with the test override);
`fileTransportBlockedByDefault`; `bundleFetchAllowed`; `coreWorktreeRedirectIgnored`; `lfsFilterPinnedOverLocalOverride`;
`noLfsDriverForUserWithoutLfs`; `submoduleChildGitNotSpawned`; `aliasFallbackNeverRuns` (repository `alias.lfs` and
`alias.credential-x` with the programs missing). Added for the second critic's items and this revision's survey:
`submoduleInlineDiffChildNeverRuns` (superproject `diff.submodule=diff`, a submodule `diff.<d>.command` marker, full
`diff <base> --`: no marker, and the gitlink line still shows; M1); `submoduleSummaryChildNotStarted` (`status.submoduleSummary=true`,
`commit` with nothing to commit: no `git submodule summary` child); `nothingToCommitSubmoduleFilterPinned` (a submodule clean-filter
marker and a touched file: no marker by default; with `submodule.<name>.ignore=none` the test records that the marker runs, which is
chain 23, so a git change that closes it is noticed); `fetchDoesNotRecurseDespitePerSubmoduleKey`
(`submodule.<name>.fetchRecurseSubmodules=true` and a submodule `remote.origin.uploadpack` marker with the test override: no marker);
`mergeTreeIsHookFiring` and `readVerbWithTextconvIsHookFiring` (M5); `lfsBareCommandRewrittenToAbsolute` (S4).

Executables: `relativeAndAgentRootPathEntriesDropped`; `gitResolvedToAbsoluteRealpath`;
`versionProbedOncePerIdentityAndAgainAfterChange` (a fake `git` script whose modification time changes);
`unparseableVersionTreatedAsAboveCeiling` (`version == nil`, LOG1 `version=unknown`, row b emitted, nothing refused; as first
written it also expected hook-firing calls refused, S1, withdrawn by H3-D54); `appleShimResolvedThroughXcrun` (with the shim path, the
`xcrun` path and the selection link injected: the real path is spawned, and a changed link target re-runs the lookup);
`probeRunsInEmptyDirectory`. User programs: `keepsOnlySystemAndGlobalScopes`;
`dropsEntriesFromAgentWritableFiles` (a global include into an agent-writable directory); `capsAndTruncation`;
`cacheInvalidatedByGlobalConfigChange`; `valuesNeverLogged`. Notices: `dedupesPerRepositoryKindAndKeys`;
`redactionHidesUrlSubsections`; `repositoryHashIsStable` (pure: the first 8 hex digits of SHA-256 of the UTF-8 bytes of the string
given, no file system access; H3-D118).
**`HostGitNotices.log` (H3-D123; inside C's size, about 0.05 day).** C fills it with a `Logger(subsystem: "com.nucleic",
category: "hostgit")` (the app's convention: `gitCredentialLog` in `GitHubCredentials.swift` is `com.nucleic` / `gitcred`), the line
logged as a public string at the level its row of 3.13 gives (read from the line's leading `hostgit.<name>` token in a private
table), and lock-protected de-duplication state, a dictionary from key to last write time, bounded at **256 keys**: when full,
entries older than `dedupeInterval` are dropped first, then the oldest. Tests: `logLineWrittenOncePerIntervalPerKey`,
`logLineWithNilKeyAlwaysWritten`, `logDedupeStateIsBounded` (clock and sink injected, no sleeps).

**C's share of e7** (0.25 of e7's 0.5, written by C's writer in C's files): `prepare` honours `keepsRepositoryPrograms` (rows c1,
c2, d1, d2 omitted, row e limited to keys still pinned, `GIT_SSH_COMMAND` only from the caller or the inherited environment,
`GIT_SSH` kept; 3.6.4, 3.6.6). Tests: `prepareOmitsC1C2D1D2OnlyWhenExempt` (pure, in `HostGitHardeningTests.swift`);
`exemptLocationKeepsLocalSshCommand`, `exemptLocationKeepsLocalCredentialHelper`, `exemptLocationKeepsLocalSigning` (real git, in
`HostGitHardeningGitBehaviourTests.swift`).

**Part D: the app runner (3.0 days; its writer also writes R2, 1.75 after step 0b (0.75 as first sized), in the same region).** Step 0's revision adds 1.0: the
pass-through rule in the three spawn paths and the five `SpawnArgumentLimitTests` (T2, 0.25), seam T1 (`HostGitTestTrustTrait`
appended to `Support.swift` and the trait on the `@Suite` line of the 21 files step 0 lists, 0.5), and seam T5 (the signing test,
0.25); `productRunnersAreGitOrGh` is in its new test file. `version254RefusesCommitAllowsStatus` becomes
`version254RunsCommitInProfile`. The list of existing files whose `@Suite` line D edits is step 0's corrected list (T4) plus the 21
of T1, except files another part owns. The first revision added 0.5: the read-class
`noRepository` result (M6), the quarantine check before spawn and the work tree's identity in the after-call check (M3, S6), the
`.localGitTransport` trait in place of the fixture's setter (S3), and their tests. D's share of e7 is one line in `prepareSpawn`
(`keepsRepositoryPrograms` from the snapshot) and test `runnerSetsKeepsRepositoryProgramsFromSnapshot`, inside D's 2.0. **From
H3-D120 the two trait bodies in `Support.swift` are part D0's** (wave 1, below); D keeps every `@Suite` edit, and its size is not
reduced (the bodies were a few lines of T1's 0.5 and of the first revision's 0.5). **Which hash where (H3-D118):** D checks
`HostGitQuarantine.contains(repositoryHash: HostGitProfile.repositoryKey(commonDirectory: location.commonDirectory))` before every
located spawn, adds that key after a failed after-call check, and itself logs LOG2, LOG3 and LOG6 and fills every
`HostGitRefusal(…repositoryHash:)` and `HostGitNotice` with `HostGitNotices.repositoryHash(commonDirectory:)` of the same string;
the 16-digit key is never logged, thrown or posted.

| File | Region |
|---|---|
| `Sources/NucleicCore/Git/GitRunner.swift` | `maxArguments` (147); `pointAtExecutable` (120-140): takes the prepared absolute path; new private `prepareSpawn` placed directly after `withCredentials` (after line 107); the preludes of `run` (262-276), `runRedirected` (398-413) and `runStreamingInput` (559-573), each replaced by `prepareSpawn`; in each of the three, after the child's termination and before the result is returned, the after-call check (3.5.4); in `run`, the LFS step for verb `push` (calls part I: R5's form for every push with a location, which is always profiled, with the call's own `readLocation`; the plain form only for a push with no location, 4.1) and the mapping of "transport 'file' not allowed" to notice M4 and LOG7. Part R2: step 4 of 3.1 inside `prepareSpawn`, and the completion of a pending replay before a profiled call (`HostGitLaunchRecovery.completePendingReplay`). e7: `keepsRepositoryPrograms` set in `prepareSpawn` |
| the app test files step 0 lists, **except `NvrsionPromotionSafetyTests.swift`** (part H's; second critic, S7) | **every** `@Suite` attribute line of the file and nothing else (dispatch check, H3-D112: six of these files have several, `WorktreeManagerTests` four and `ProjectionRetireTests`, `LockAuthorityWaitTests`, `LockDenialWordingTests`, `ProjectRelocatorTests` and `RemoteIntelligenceLevelMemoTests` two each; a trait only sets a task-local, so it is harmless on a suite that does not need it): add `.localGitTransport` (T4's corrected list: `AutoshipPushTests`, `HydrangeaMaterializationMacVerticalSliceTests`, `PullRequestFlowTests`, `WorktreeManagerTests`, `TransferGitTests`, `PeerTransferChannelTests`, `ResuscitationLoopbackTests`, `ProjectClonerTests`; not `GitHubPublishGateTests`) and `.hostGitTestTrust` (T1's 21 files: `AppStoreTests`, `OrchestraSupervisorLockTests`, `ProjectionRetireTests`, `LockLifecycleLeakTests`, `OrchestraSupervisorModelTests`, `OrchestraRebindTests`, `OrchestraWorkerModelReservationTests`, `AppStoreHydrangeaNodeLifecycleTests`, `AppStoreOrchestraLockOwnerTests`, `WorkerHandoffTests`, `HydrangeaMaterializationMacVerticalSliceTests`, `MeshDispatchRebalanceTests`, `OrchestraRestartRecoveryTests`, `AppStoreMeshRefLeaseTests`, `LockAuthorityWaitTests`, `LockDenialWordingTests`, `OrchestraWorkerSlotTests`, `ProjectRelocatorTests`, `RemoteIntelligenceLevelMemoTests`, `RemoteIntelligenceSyncTests`, `UnifiedProjectionEndToEndTests`) |
| `Tests/NucleicCoreTests/SpawnArgumentLimitTests.swift` | the five exact-boundary tests (T2) |
| `Tests/NucleicCoreTests/WorktreeManagerTests.swift` | `integrateFiresOnSignedWhenCommitIsSigned` (611-655) only (T5), besides its `@Suite` line |
| `Tests/NucleicCoreTests/GitRunnerHardeningTests.swift` | new file |

Consumes parts A, B, C, I (with R5's overload), R1 (with `HostGitRepositoryLock`), R6 and K0 (`GitIndexFile`), all compiled as
stubs by wave 0. Provides an unchanged public API. Tests (fake git recording argv and environment):
`allThreeSpawnPathsGetTheSamePrefix`; `spawnsAbsoluteExecutableNotEnv`; `credentialFlagsComeAfterPins`;
`spliceStillSeesUnhardenedArgs` (the provisioned detection is unchanged); `batchesFitUnderCeilingWithPrefix`;
`diagnosticCommandStringHasNoPins`; `locationRefusalThrowsBeforeSpawn` (the fake git is never invoked);
`version254RunsCommitInProfile` (a fake git reporting 2.54.1: `commit` and `status` both run, in the profile; replaces
`version254RefusesCommitAllowsStatus`, H3-D54); `localRemoteFailurePostsM4`; `identityChangeAfterCallPostsM5` (a fake git that rewrites
`commondir` while it runs); `lfsStepRunsBeforePush`; `commitNeverLandsInForeignRepo` (real git: a worktree whose `.git` was
pointed at another repository before the call; the runner refuses, and the other repository's refs, index and objects are
unchanged). Added: `firstSessionInitialisesSandboxedFolder` (real git, `HostGitTrust.$override` with the folder's project
sandboxed: `WorktreeManager.create` in a folder with no repository probes, gets status 128, initialises it and creates the worktree;
M6); `quarantinedRepositoryRefusedBeforeSpawn` (after `identityChangeAfterCallPostsM5`, a status call in the same repository
never reaches the fake git; another repository is unaffected; S6); `workTreeSwapAfterCallPostsM5` (a fake git that renames its
work tree and puts a link in its place while it runs: M5, LOG3 `worktree-identity`, quarantine; M3); `localRemoteRefusedOutsideTrait`
and `localRemoteAllowedInsideTrait` run concurrently (S3).

**Part D0: the two app test traits (0.1 day; wave 1; H3-D120).** Fills the bodies wave 0 stubbed, so that any part may name the
traits on a `@Suite` line from wave 1 on (D's 28 files, H's file if it ever needs one, and the new test files of B, K0, H, R1, R6
and R7 when they build a control-base fixture or a local remote). Needs only wave 0's declarations, which it reads and never calls
into a stub: the `@TaskLocal` stored properties `HostGitSpawnPolicy.$testOverride` and `HostGitTrust.$testTrustedPrefixes`, the
stored `HostGitSpawnPolicy.allowingLocalClone`, and the existing `ProjectCloner.controlBase` and `GitWorktreeManager.canonical`.

| File | Region |
|---|---|
| `Tests/NucleicCoreTests/Support.swift` | the two traits wave 0 appended (`LocalGitTransportTrait`, `HostGitTestTrustTrait` and their `extension Trait`), bodies only; no other line |
| `Tests/NucleicCoreTests/HostGitTestTraitsTests.swift` | new file |

What each does (4.1, 3.7, seam T1): `LocalGitTransportTrait.provideScope` runs `function` inside
`HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone)`; `HostGitTestTrustTrait.provideScope` runs it inside
`HostGitTrust.$testTrustedPrefixes.withValue([GitWorktreeManager.canonical(ProjectCloner.controlBase) + "/nucleic-tests-"])`. Both
`#if DEBUG`, with `try await function()` alone otherwise; `isRecursive` stays `true`; `localGitTransport` and `hostGitTestTrust`
return `Self()`. About 20 lines of bodies. Test `traitsSetOnlyTheirTaskLocals` (three tests run concurrently: one with
`.localGitTransport` sees `HostGitSpawnPolicy.testOverride == .allowingLocalClone` and empty prefixes; one with `.hostGitTestTrust`
sees the one prefix and a nil override; one with neither sees neither); it reads the task-locals directly, never
`HostGitSpawnPolicy.effective` (part A's) or `HostGitTrust.current` (part B's), so it reaches no stub. Its suite runs at once
(5.9, rule 8).

**Part E: the SDK copy and runner (3.25 days; 3.0 before the third review).** Step 0's revision adds 0.75: the pass-through rule in the SDK runner (T2, 0.25),
one `LocalGitTransportTrait` in each of `HydrangeaCoreTests`, `HydrangeaNodeTests`, `HydrangeaConvergenceTests` and
`HydrangeaTransferTests`, and the trait on the corrected list's `@Suite` lines (T4: the 13 files of step 0's kind A2, which already
include `RootLaneMarkerTests`, `ProjectConvergenceFollowerTests` and `TransferRepositoryTests`, the three the plan's first list
missed; listed in the table below, 0.25), and seam T6 (0.25). The calls
from the three preludes into part R8's profile are E's lines; R8 writes the profile itself. `unknownVersionRefusesHookFiring`
becomes `unknownVersionLogsOnly`. **The third review adds 0.25** (the second critic's should-change on the SDK's after-steps): E
writes, in its region of the SDK `GitRunner.swift`, the after-child calls in each of the three spawn paths (the listings of
`S/config`, `applyReplay` with the `commonIdentity` that E took with an `lstat` of `C` before the spawn, `fixUpWorktree` after
`worktree add|move`, the link check, the refusal of `refusedArgument`), all by calling R8's frozen declarations; step 5a in `location(cwd:args:)`; and `GIT_OBJECT_DIRECTORY`, `GIT_NO_LAZY_FETCH` and row g in
`prepare`. Tests `sdkChildLinkOfCommonDirRefused`, `sdkAfterStepsRunOnlyAfterSuccess`. From the dispatch check, E's runner code
takes the listed admin directory name before a `worktree remove --force` (`HostGitSDKProfile.listedAdminDirectoryName`, H3-D104)
and passes it to `removeProfile` after; inside the one call of step 0b, no size.

| File | Region |
|---|---|
| `hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift` | new file (4.2); wave 0 writes its declarations as stubs, E the bodies and the `package` version cache |
| `hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift` | `pointAtExecutable` (69-126): the filtered search path, no entry resolved against `cwd`; the preludes of `run` (171-179; the function starts at 165), `runRedirected` (269-278; 263) and `runStreamingInput` (405-414; 401); in each of the three, before the spawn the `lstat` of `C` (`commonIdentity`) and, after the child's termination and before the result is returned, the after-steps of 3.12.7 (calls into R8) |
| `hydrangea/Sources/HydrangeaConvergence/ProjectConvergenceFollower.swift` | the three `commit-tree` argv: in `replayRoot` (about line 211), `recordApplied` (244) and `recordLaneApplied` (316), each gaining `--no-gpg-sign` (H3-D15) |
| `hydrangea/Tests/HydrangeaCoreTests/HostGitHardeningTests.swift` | new file |
| `hydrangea/Tests/HydrangeaCoreTests/HostGitTestTraits.swift` | new file: a `LocalGitTransportTrait` like the app's, setting `HostGitHardening.$testLocalTransport` |
| T4's twelve hydrangea suite files (step 0's kind A2; dispatch check, H3-D112): in `hydrangea/Tests/HydrangeaNodeTests`, `HydrangeaLaneMirrorTests.swift`, `HydrangeaLaneSeededResetTests.swift`, `HydrangeaSharedWorktreeLaneTests.swift`, `Convergence/HydrangeaNodeLanesWave3Tests.swift`; in `hydrangea/Tests/HydrangeaConvergenceTests`, `RootLaneMarkerTests.swift`, `ProjectConvergenceFollowerTests.swift`; in `hydrangea/Tests/HydrangeaCoreTests`, `HydrangeaProjectMaterializationTests.swift`, `HydrangeaSnapshotRestoreTests.swift`, `HydrangeaLockFenceTests.swift`, `HydrangeaServiceTests.swift`, `HydrangeaServiceRestoreTests.swift`; in `hydrangea/Tests/HydrangeaTransferTests`, `TransferRepositoryTests.swift` | every `@Suite` attribute line of the file (each has one at `bc51b9825`): add `.localGitTransport` |
| `hydrangea/Tests/HydrangeaNodeTests/Convergence/HydrangeaLaneTestMesh.swift` (the thirteenth file of kind A2: a shared helper with no suite) | in `LaneTestMesh.make(…)`, only the local `clone` of the standby repository (about line 295) wrapped in `HostGitHardening.$testLocalTransport.withValue(true) { … }`. About twenty `HydrangeaNodeTests` suites build their mesh through this helper; one edit here covers them all, so none of them needs the trait for it (H3-D112) |
| `hydrangea/Tests/HydrangeaNodeTests/HostGitTestTraits.swift`, `hydrangea/Tests/HydrangeaConvergenceTests/HostGitTestTraits.swift`, `hydrangea/Tests/HydrangeaTransferTests/HostGitTestTraits.swift` | new files: the same trait, one per test target (T4) |
| `hydrangea/Tests/HydrangeaCoreTests/HydrangeaSnapshotRestoreTests.swift` (4612-4628), `HydrangeaServiceTests.swift` (`installUnstableWorkingTree`, 1525-1534) | the filter set inside `HostGitHardening.$testCarriesRepositoryFilters` (T6) |

Consumes nothing from the app. Provides 4.2. Tests: the pure pin, hook-switch, verb-class and verb-flag cases of part C;
`structuralLocationRule` (foreign pointer, `commondir` in a main `.git`, back-link mismatch); `bundleFetchAllowedOtherTransportsBlocked`
(run concurrently with a test inside the trait, so a leak would show; S3);
`relativePathEntriesNeverResolveAgainstCwd` (a `git` script in `<cwd>/bin` with `PATH=bin:/usr/bin` is not run);
`followerCommitTreeNeverSigns` (a marker `gpg.program` with `commit.gpgsign=true` in the throwaway repository does not run);
`debugTestTransportTaskLocalAndCallEnvironment`; `linkedWorkTreeRefused` (the SDK form of M2: a work tree replaced by a link to
another real repository is refused); `pathThroughLinkAboveWorkTreeAccepted` (a temporary directory reached through `/var` on macOS,
or a test-made link above the work tree on Linux); `unknownVersionLogsOnly` (an unknown version is logged and nothing is refused;
replaces `unknownVersionRefusesHookFiring`, S1, withdrawn by H3-D54). (As revised after the second critic, part E was 2.25 days,
of which 0.25 for the SDK's walk, its task-local and their tests; it is 3.25 now, as the heading says.)

**Part F: parity (0.75 day).** Owns new `Tests/NucleicCoreTests/HostGitHardeningParityTests.swift`. Consumes the two public
runners only. Tests: `fixedPinsIdentical`, `hookSwitchesIdentical`, `verbFlagsIdentical`, `lockedEnvironmentIdentical`,
`declaredDifferencesAreExactlyTheListed` (the table of 4.3; any other difference fails). Step 0's revision adds 0.25:
`profileEnvironmentIdentical` (`GIT_COMMON_DIR` is each runner's `S`, the config variables identical), `profileKeyListsIdentical`,
`inertQueryListsIdentical`, `passThroughIdentical` (a fake named `fake-git-x` gets nothing from either runner). The SDK's lists are
`package` declarations of another Swift package (`hydrangea`), which `NucleicCoreTests` cannot name, so F compares them by behaviour
through the two public runners, as the rest of its suite does: the key lists by the `S/config` each runner builds for a throwaway
repository whose `<C>/config` holds one entry per key of R6's fixture (a `userFilesOnly` key then reaches neither `S/config`), read
by a fake `git` that copies `$GIT_COMMON_DIR/config` out; the inert list by which calls get
`GIT_COMMON_DIR` (check of the dispatch check's revision; no size).

**Part G: scratch mounts and the gate (1.5 days).**

| File | Region |
|---|---|
| `Sources/NucleicCore/Runtime/ScratchContainerMounts.swift` | new file |
| `Sources/NucleicCore/Runtime/NucleicPlatformTools.swift` | in `register(...)` (starts at 582), the `linux_container` registration (692-702): capture `run.container` and `run.vmShareRoots.first` and pass them on; `handleLinuxContainerCall` signature (2523-2525); in its `create` branch, the mount block (2570-2582: its comment from 2570, `var mounts` at 2578, the `GitDirResolver.commonDirMount` call at 2580) replaced by `ScratchContainerMounts.select`, and `verifyAtMountTime` directly before `manager.ensureRunning(spec)` (2611); the refusal reply (M9) and LOG10/LOG11 |
| `Sources/NucleicCore/Git/GitDirResolver.swift` | whole file: delete `commonDir(forWorktree:)` and `commonDirMount(forWorktree:readOnly:)`, keep `parseGitdirPointer` and the type comment rewritten |
| `Sources/NucleicCore/AppStore+HydrangeaGate.swift` | `hydrangeaGateSessionInfo` (404-414): `gitDir` = the session's project's recorded common directory |
| `Sources/NucleicCore/SessionController.swift` | `vmShareRoots` (713-720) only: extracted into `static func vmShareRoots(for project: Project?) -> [String]`, the private property calling it |
| `Tests/NucleicCoreTests/ScratchContainerMountsTests.swift` | new file |
| `Tests/NucleicCoreTests/GitDirResolverTests.swift` | rewrite: only the `parseGitdirPointer` cases remain |

Consumes parts A and B. Must not touch `SessionController.containerSpec`. Tests (temporary directories built by a real
`git worktree add`; no container runtime): `perSessionLayoutSelectsRootOnly`; `customWorktreeBaseOutsideRootAdded`;
`nestedParentMountDropped`; `sharedLayoutSelectsControlBase`; `nestedProjectRootRefused`; `dotGitPointerRedirectRefuses`;
`commondirRedirectRefuses`; `backLinkMismatchRefuses`; `dotGitReplacedByLinkRefuses`; `worktreeReplacedByLinkRefusesAtMountTime`;
`rootReplacedByLinkRefusesAtMountTime`; `noParentRefuses`; `gateGitDirIsRecordedRoot`; `vmShareRootsFirstIsCanonicalProjectRoot`
(pins H3-D14); `agentMessagesNameNoPath`.

**Part H: nvrsion trailers and staging (0.75 day).** This revision adds 0.25: `land` and `recover` stage and commit through part
K0's `HostGitStaging.withCheckedIndex`, which also compares the work tree's identity between `add` and `commit` (M3, M4).

| File | Region |
|---|---|
| `Sources/NucleicCore/NvrsionTrunk.swift` | third review: in `ensureTrunk(root:trunkPath:trunkBranch:base:)` (105-…), the `worktree prune` at 118 becomes `HostGitWorktreeAdmin.prune(location:path: trunkPath, dataRoot:)` with the location resolved for `root` (3.12.4; no size: one call). And the commit argv in `land` (176-181), `recover` (283-287), `trunkPromotionBody` (504-508) and `commitSessionFiles` (651-655): each run of `--trailer X` pairs becomes one extra `-m "<trailer lines>"` paragraph; a new `static func trailerParagraph(_ lines: [String]) -> String` after `commitSessionFiles`; in `land`, the `add` and commit of each attempt (176-181) and in `recover`, its `add -A` and commit (276-287), wrapped in `HostGitStaging.withCheckedIndex`, both calls passing `GIT_INDEX_FILE` and `beforeCommit()` called between them |
| `Tests/NucleicCoreTests/NvrsionPromotionSafetyTests.swift` | `aFailedCommitLeavesTheRootAndBaseExactlyAsTheyWere` (394-408): the commit fails through an `index.lock` in the trunk's git directory instead of a `pre-commit` hook, because hooks no longer run |
| `Tests/NucleicCoreTests/NvrsionTrailerParagraphTests.swift` | new file |

Consumes part K0, and from the third review B's resolver and R6's `HostGitWorktreeAdmin` (declarations compiled by wave 0). H also
owns every `@Suite` line of `NvrsionPromotionSafetyTests.swift` (it adds `.hostGitTestTrust` or `.localGitTransport` there if S0-6
lists the file for a trait). S0-6 lists it only for the hook at 397, which H replaces with an `index.lock`; its fixture is an
uncontrolled `GitTestRepo()` with no remote and it is on neither T1's nor T4's list, so H adds no trait to its one `@Suite` line (15
at `bc51b9825`). Should H need one after all, naming it in wave 3 is safe: part D0 fills both traits in wave 1 (H3-D120). Tests:
`ensureTrunkPrunesOnlyItsOwnStaleRegistration` (third review); `trailersParseIdenticallyToTrailerFlag` (`git interpret-trailers --parse` gives the same trailers for both
messages); `trailerAliasCommandDoesNotRun` (a marker under `trailer.<alias>.cmd`); `landStillCommitsOnePerEdit`;
`landRefusesIndexEntryOutsideWorkTree` (a spec that is a directory and an index entry `<spec>/../../<outside file>`: nothing is
hashed from outside and nothing is committed); `recoverUsesCheckedCopy`.

**Part I: Git LFS (0.75 day; its writer also writes R5, 0.25, appended to the same file).**

| File | Region |
|---|---|
| `Sources/NucleicCore/Git/HostGitLFS.swift` | new file (4.1) |
| `Tests/NucleicCoreTests/HostGitLFSTests.swift` | new file |

Consumes parts A, C. Tests: `parsesAppPushForms`; `lfsPushRunsBeforePush` (a fake `git-lfs` on the search path in the temporary
directory records its argv; the throwaway repository has `filter=lfs` in `.gitattributes`); `gitLfsRunByAbsolutePathNeverGitLfs`;
`aliasLfsNeverRuns`; `missingGitLfsDetectedWithoutGit` (the fake git records no call); `nonLfsRepositoryUntouched`.

**Part J: AppStore (1.75 days; the landing's only `AppStore.swift` writer).** Step 0's revision adds 0.25: the pending scopes
for materialisation and safe-move, the SDK profile root in the augmenter line, and tests `materializationProbeSucceedsInsideControlBase`
and `safeMoveIntoControlBaseRepairsAndVerifies` (real git, a test control base registered as an agent-writable root; each fails
without its scope) and `sdkProfileRootSetOrEmpty`; `pendingScopeAcceptsOnlyItsRoot` is renamed as 3.2 says (B's test). The first
revision added 0.5: the pending scope in three
flows with their tests (M6), and the per-owner publish (S3). Every site below was re-read at `e3a1888e4` (wave 0's first step,
`.orchestra-notes/h3-wave0a.md`) and is at the line given: the `didSet` 695-698 inside the property 694-699; the augmenter 4447;
`addClonedProject` 6397 with `detectDefaultBranch` at 6445; `createProject` 6480 with the block at 6531-6539 (`initRepo` 6533);
`materializeHydrangeaProject` 6832 with the probe at 7021-7022; `runCloneIntoControl` 8372-8448 (clone 8403, adopt 8420, detect
8427); `runMove` 8508 with 8567-8568; `activateConflictArbitration()` 9692-9696. P1's committed hunks (`18e89e855`, `e3a1888e4`)
are at 33577-33705, in `SyncHostBridge`, outside every site.

| File and region | Change |
|---|---|
| `AppStore.swift`, the `projects` stored property's `didSet` (694-699) | one added line: `publishHostGitTrust()` |
| `AppStore.swift`, `addClonedProject(name:gitURL:nucleicControl:destinationParent:branch:)` (starts 6397), the `detectDefaultBranch` call (6445) | wrapped in `HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(destination))` when `nucleicControl` is true |
| `AppStore.swift`, `createProject(name:parentDir:nucleicControl:initGitRepo:)` (starts 6480), its `initRepo` call (the `if nucleicControl \|\| initGitRepo` block, 6531-6539) | `try await HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(destination)) { try await ProjectCloner().initRepo(at: destination, branch: branch) }`, only when `destination` lies inside an agent-writable root (always for `nucleicControl`) |
| `AppStore.swift`, `runCloneIntoControl(_:project:log:)` (8372-8448) | before the clone, `HostGitLocationResolver.checkWorkTree(source, trust: HostGitTrust.current)`; a refusal fails the convert through its existing failure path with M8's text; the clone at 8403 becomes `try await HostGitSpawnPolicy.$current.withValue(.allowingLocalClone) { try await cloner.clone(from: source, into: destination) }` **inside** the `Task.detached` closure (`clone` needs no location, 3.5.1 step 2, so it needs no pending scope); `adoptUpstreamRemote` (8420) and `detectDefaultBranch` (8427) wrapped in `HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(destination))`, computed once after the clone exists |
| `AppStore.swift`, `activateConflictArbitration()` (9692-9696) | one added line: `activateHostGitNotices()` |
| `AppStore.swift`, the `init` line that installs `HydrangeaCore.GitRunner.searchEnvironmentAugmenter` (4447) | the closure also sets `HYDRANGEA_HOSTGIT_PROFILE_ROOT` (3.12.7): `<dataRoot>/host-git/sdk`, or empty when the data root lies inside an agent-writable root |
| `AppStore.swift`, `materializeHydrangeaProject(...)` (6832 onward), the `rev-parse --path-format=absolute --git-common-dir` probe at `finalPath` (7021-7022) | wrapped in `HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(finalPath))` (3.2; step 0) |
| `AppStore.swift`, `runMove(_:project:oldRoot:newRoot:log:)`, the `relocator.repairGit` and `relocator.verify` calls (8567-8568) | both wrapped in one `HostGitTrust.$pending.withValue(GitWorktreeManager.canonical(newRoot))` (3.2; step 0) |
| `AppStore+GitRecovery.swift`, `recoverInterruptedGitOperations()` (229-240) | after `projects = try await database.loadProjects()`, `HostGitTrust.merge(projects: projects, by: self)`; third review, signature from the dispatch check (H3-D105, H3-D106): then `let sessions = (try? await database.loadAllSessions()) ?? []` and one call, `await HostGitLaunchRecovery.run(worktrees:trust:dataRoot:probe:)`, with each session's `worktreePath` paired with its project's `rootPath`, `HostGitTrust.current`, `NucleicPaths.dataRoot` and a probe through `GitRunner()`; it completes pending replays, fixes up every recorded worktree and runs the launch sweep of the app's own profile folders, never the SDK root's (3.12.2, 3.12.4; R6's and R1's functions; H3-D117), before the scan at 242. This is the launch sweep's only caller, so `AppStore.swift` gains no line for it |
| `AppStore+HostGit.swift` | new file (4.1); `hostGitNoticeText` is `nonisolated` (H3-D121) and is where the display name enters a message: `presentHostGitNotice` finds the project whose recorded common directory equals `notice.commonDirectory` and passes its name, never matching by a hash; with no such project the text says "this repository" (H3-D119) |
| `Tests/NucleicCoreTests/AppStoreHostGitTests.swift` | new file |

No other `AppStore.swift` region is touched by H3. Tests: `noticeWordingControlAndNonControl`; `keysRedactedAndCapped`;
`noValueEverInText` (a config value `VALUE-MARKER-1` never appears in any notice text); `trustPublishedOnProjectChange`;
`convertToControlLocalCloneStillWorks` (real git: a local source repository clones under the policy and fails without it, at the
`ProjectCloner.clone` level; the "fails without it" half runs outside the `.localGitTransport` trait); `convertRefusedForPointerAtRoot`.
Added (M6, each with real git, a test control base registered as an agent-writable root through the store's own publish, and the
destination absent from the snapshot): `newControlProjectInitSucceeds` (`createProject` with `nucleicControl` creates the project and
its seed commit); `clonedControlProjectDetectsDefaultBranch` (a source whose default branch is `master`, cloned with
`addClonedProject`, registers `master`); `convertAdoptsUpstreamRemote` (after the convert, the new project's `origin` is the source's
upstream, not the local folder); `pendingScopeEndsWithTheCall` (a call into the destination after the scope, before
`loadProjects()`, is refused). S3: `twoStoresPublishWithoutDroppingEachOther`. Third review: `launchRecoveryCompletesPendingReplayAndFixesUp`
(a journal entry written before a simulated crash is replayed into `<C>/config` by `recoverInterruptedGitOperations`).

**Part K0: staging through a checked copy of the index (2.35 days; 2.25 before the dispatch check).** Section 3.14; owner answer f (2026-11-16): in landing 1.
Step 0's revision adds 0.25: the two-pass parse that finds `link` before checking entries, and the lock retry (3.14); tests
`refusesSplitIndex` (now with a real split index) and `lockRetriedThenRefused`.

| File | Region |
|---|---|
| `Sources/NucleicCore/Git/HostGitIndexGuard.swift` | new file (4.1) |
| `Sources/NucleicCore/Git/WorktreeManager.swift` | `finalize(_:commit:onCommit:)` (760-779), `finalizeForShip` (782-807, its `@discardableResult` at 781) and `commitStaged` (810-826): the `.auto` branch and `finalizeForShip`'s body run inside `HostGitStaging.withCheckedIndex`, with `GIT_INDEX_FILE` passed to `GeneratedOutputGuard.stageAll(in:git:env:)`, `rm --cached`, `diff --cached` and `commit`, and `beforeCommit()` called directly before `commit`; `commitStaged` gains an `env` parameter (private) |
| `Tests/NucleicCoreTests/GitIndexFileTests.swift`, `HostGitStagingTests.swift` | new files |

Consumes parts A and B, and from the dispatch check R6's `HostGitDescriptorFiles` (`openDirectory`, `lock`, `readRegularFile`,
`commitLock`, `abandonLock`), all compiled as stubs by wave 0. Sizes: the parser and rewriter with both hash formats and version 4
(0.75), the procedure with the lock, the copy, the write-back and the identity comparison (0.5), the two `WorktreeManager` call
sites (0.25), tests (0.5); **the dispatch check adds 0.1** (K0 is 2.35; H3-D113): steps 2, 3 and 6 of 3.14 through a descriptor of
`GIT_DIR` opened with the location's identity, in place of `SessionFileOpen.createExclusive`, `readRegularFile` and `replaceEntry`
by path, and test `indexWriteNeverFollowsALinkedGitDirectory` (the trunk's or worktree's git directory renamed and replaced by a
link after the location was resolved: the call refuses, nothing is written in the link's target). **Which hash where (H3-D118):**
at a work-tree change between `add` and `commit`, `beforeCommit` adds `HostGitProfile.repositoryKey` of the location's common
directory to `HostGitQuarantine`, logs LOG3 and LOG6 and posts M5 with `HostGitNotices.repositoryHash` of the same string, and
throws `HostGitRefusal.quarantined(repositoryHash:)` with that 8-digit hash; LOG16 and LOG17 use the 8-digit hash too. Tests, parser
(fixtures written by real git with `index.version` 2, 3 and 4, and one with `extensions.objectFormat=sha256`): `parsesVersions2To4`;
`parsesSha256Index`; `refusesClimbingEntry` (the second critic's fixture: a placeholder entry whose name bytes are rewritten to
`../secret/id_key` and whose trailer is fixed); `refusesDotGitSpellings` (`.GIT/x`, `.git /x`, `git~1/x`, an HFS-ignorable
spelling); `refusesLeadingSlashEmptyComponentAndBackslash`; `refusesUnsortedEntries`; `refusesSplitIndex`; `keepsSparseDirectoryEntries`;
`refusesUnknownRequiredExtension`; `dropsOptionalExtensionsAndRehashes` (the rewritten file passes `git ls-files --stage` and
`git status` on git 2.39 and on the test machine's git); `acceptsZeroTrailerAndWritesRealHash`; `refusesTruncatedFile`;
`parsesHundredThousandEntriesWithinBound` (a synthetic index; records the time). Staging (real git): `outsideEntryNeverHashed` (the
outside file's content is in no object after `finalizeForShip`, the call is refused with M10, and the real index is unchanged);
`finalizeThroughCopyMatchesPlainRun` (an honest repository: the commit's tree and the index afterwards equal a run without K0);
`indexLockHeldDuringStaging`; `existingIndexLockFailsLikeGit`; `failedCommitLeavesIndexUntouched`;
`workTreeSwapBetweenAddAndCommitSkipsCommit` (an injected hook between the two renames the work tree and links it elsewhere: no
commit, M5, quarantine; M3); `copyDirectoryInsideAgentRootRefused`.

**Part P: the pre-land hook's label (0.25 day; owner answer e5, H3-D52).**

| File | Region |
|---|---|
| `Sources/NucleicApp/Sheets.swift` | `ProjectSettingsSheet`, the caption under the "Pre-land check" field (532-534) only |

The caption gains one sentence after its two: "It runs on this Mac, outside the sandbox, at every edit, on files the agent wrote."
Consumes nothing; no test (a string in a SwiftUI view; drill O5 reads it). The command still runs as configured; G2 moves it into
the container later.

**Freeze (supervisor, 1.25 days after step 0b, 1.0 before it; step 0's revision adds 0.25):** section 4.1's blocks for parts A to K0 and option R's parts (R5's
overload, R6's file and the SDK's R8 file included), the e7 fields, the test seams' declarations, 4.2, 4.3, the pin list and order of
3.6.1, the inert-query list of 3.3, the event list of 3.4, the carried and never-carried key lists (from S0-14), the message texts
of 3.10 (M11 and M12 new), P's sentence, the index rules of 3.14 with the two-pass parse. The third review adds 0.25: the new
declarations of 4.1 and 4.2 (`HostGitDescriptorFiles`, `HostGitWorktreeAdmin`, `HostGitReplayPlan`, `HostGitReplayJournal`, the
changed `HostGitAfterCall`, `HostGitReadLocation` and refusal cases), row g's verb list, `inertRevParseArguments`, the irrelevant-key
list, and messages M3's variant, M11b, M13 and M14 (M14 is built: question i was answered a). **Step 0b adds 0.25** (H3-D97): the
freeze begins by re-reading every edit region of 5.3 and 5.4 at the commit from which landing 1 is dispatched (S0-7 again; 5.9),
and freezes the changed declarations (`HostGitKeyValue`, `HostGitConfigChange`, `configText` with `worktreeKeysText` and
`parseListing`, `HostGitCommitPrecheck` and `commitPrecheck`, `profileDirectory`, `removeProfile` and `sweep`, the `dataRoot:` of
`HostGitWorktreeAdmin`, `HostGitProfileKeys.matches` and `userFilesOnly`, and the SDK's matching declarations with
`HostGitSDKWorktreeAdmin.writeGitdir`), the three key lists in the notation of the matcher with the keys of S0-14 classified,
and the documented-key fixture of `everyDocumentedKeyIsClassified`. (The heading's 1.25 omitted the third review's 0.25: the freeze
was 0.75 as first sized, plus 0.25 from step 0's revision, 0.25 from the third review and 0.25 from step 0b, **1.5** after step 0b,
which is what 5.7's 3.25 of freeze and integration already counted with integration's 1.75.)

**The freeze after the dispatch check: wave 0, written as code (2.0 days: 1.5 + 0.5; H3-D102).** One worker, the freeze worker,
does all of it; it is dispatched after the unrelated change P1 is committed (5.9).
1. **Re-read every edit region** of 5.3 and 5.4 at the dispatch commit (S0-7 again), correct this plan's line hints and name every
   region by function as well as by line; confirm `NvrsionTrunk.ensureTrunk`'s start point (5.9, step 1).
2. **Write every new declaration of section 4 into its final file as compiling stubs**, on both sides, as section 4's preamble says:
   the new app files of 4.1 (`HostGitTypes.swift`; `HostGitTrust.swift` and `HostGitLocationResolver.swift`; `HostGitHardening.swift`,
   `HostGitExecutables.swift`, `HostGitUserPrograms.swift` and `HostGitNotices.swift`; `HostGitLFS.swift` with R5's extension;
   `HostGitIndexGuard.swift`; `Runtime/ScratchContainerMounts.swift`; `AppStore+HostGit.swift`; `HostGitReadRepository.swift`;
   `HostGitProfile.swift`; `HostGitDescriptorFiles.swift`), the new declarations in existing app files (`GitRunner.prepareSpawn`,
   `SessionController.vmShareRoots(for:)`, and in the test target the two traits of `Support.swift`), and the SDK's two new files of
   4.2 (`hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift` and `HostGitProfile.swift`). Nothing new is `public` in the
   hydrangea package. Landing 2's block is not written. The key lists' contents and the fixture are part R6's, not the freeze's
   (H3-D108): wave 0 declares the five lists with stub initialisers.
3. **Compile both packages on the Mac** (the integration worker builds `NucleicCore` with its test target and the hydrangea package;
   a failure goes back to the freeze worker). Nothing calls a stub yet, so every existing suite is unaffected.
4. **Commit the stubs as their own commit**, then dispatch wave 1.
Size: 1.5 as after step 0b, plus **0.5**: writing 54 new types and 4 new extensions with their members (the dispatch check's count:
52 before it, plus `HostGitRepositoryLock` and `HostGitLaunchRecovery`), and two new functions in existing files (`prepareSpawn`,
`vmShareRoots(for:)`), as code on both sides, and one Mac compile cycle (about 0.75), less the key lists and fixture, which move to R6 (about
0.25; R6 grows by the fixture's generation, 5.4).

**Integration (1.75 days, option R's 0.75 included):** the compile checks of section 5.9 (wave 0's, the rolling ones and the check
before J), then one macOS build; root
`make test`; the hydrangea suites for `HydrangeaCore`, `HydrangeaConvergence`, `HydrangeaNode` and `HydrangeaTransfer`; the Linux
pass of 5.9 in a scratch container, which from this revision also runs R4's and R8's equivalence suites against git 2.39.5 and the
newest release built from source there (the gits step 0 and this revision built), so the pointer fix-up and the decoy are exercised
by real git. Windows cannot be compiled here: the builder reads every `#if os(Windows)` branch and records that.

### 5.4 Option R parts (landing 1; owner answers 0 and b, 2026-11-16; extended by step 0's revision, question h)

**R1: the app-owned directory (5.6 days after the freeze decisions; 5.5 after step 0b; 4.5 before it; 4.0 before the third review).** Owns new `Sources/NucleicCore/Git/HostGitReadRepository.swift` (4.1, option R block)
and new `Tests/NucleicCoreTests/HostGitReadRepositoryTests.swift`. Consumes parts A, B, C and R6's key lists. **Step 0's revision
adds 1.5**: the entries a write needs (`worktrees`, `reftable` and `rr-cache` links, the copies of the repository's own excludes and
attributes files), the carried-key list in place of the two option-R lists (with the user's network data keys), the required
markers, the user's driver definitions in `S/global`, the e7 keys for exempt locations, the no-location global file, the build into a
temporary sibling under one actor per common directory, the refusal in place of the fallback, and the stamp-driven rebuild after a
format change. New tests: `requiredMarkerForEveryRepositoryFilter`, `userDriverDefinitionsCarriedFromOutsideAgentRootsOnly`,
`exemptLocationCarriesE7KeysOnly`, `repositoryExcludesCopiedOnlyFromInsideRepository`, `unknownExtensionMakesProfileUnavailable`,
`concurrentBuildsYieldOneDirectory`, `carriedAndNeverCarriedAreDisjoint`, `noLocationGlobalHasUserDataKeysOnly`;
`directoryOutsideAgentRootsElseFallback` becomes `directoryInsideAgentRootRefused`. Earlier tests: `configTextHasOnlyCopiedKeys`;
`programKeysNeverCopied`; `worktreeConfigNeverEnabled`; `globalFileHasExcludesAttributesAndCopiedDataKeysOnly` (S2: the user's
system and global data keys, system before global, and nothing from a file inside an agent-writable root);
`shallowLinkedIntoReadDirectory` (S2); `directoryOutsideAgentRootsElseFallback`; `refreshedOnlyWhenStampsChange`;
`fifoInfoExcludeDoesNotBlock`; `remoteUrlKeysCopiedAsDataOnly` and `lfsLinkedIntoReadDirectory` (H3-D51). This revision adds 0.25
for the `shallow` link and the global data keys; the remote URL keys and the `lfs` link, which R5 needs in `S` and which only R1's
file can write, move 0.25 from R5 to R1 (H3-D51; option R's total is unchanged). **The third review adds 0.5**: `S/HEAD` as a link
and step 5a before every build and refresh (both critics' first and second items); the escaped `configText`/`globalText` and the
read-back (the second critic's item 6, 0.25); `namedFileSource` and the excludes and attributes rule (item 8); the markers out of
`S/config` into `HostGitReadLocation.requiredFilters` (item 7); `extensions.relativeworktrees` and `noop` (item 9); the lock-timeout
cap (S6); the refresh by lock protocol and the two-builder rule (S5, the second critic's should-change). Tests
`headIsALinkToTheRealHead`, `valueWithNewlineCannotInjectKey`, `subsectionWithQuoteRoundTrips`, `builtConfigRoundTripsExactly`,
`repositoryExcludesFileOutsideRepositoryIsCopiedOrRefused` (replaces `repositoryExcludesCopiedOnlyFromInsideRepository`),
`markersNotWrittenIntoProfileConfig`, `lockTimeoutsCapped`, `refreshNeverReplacesConfigUnderARunningWrite`,
`twoProcessesBuildingOneProfileShareIt` (two builders in two child processes), `buildRefusedWhenAChildOfCIsALink`. **Step 0b adds
1.0** (R1 is 5.5): one `S` per git directory, its name, `config.worktree-carried` with the include, `config.worktree` read only with
the extension, the admin directory's identity and `config.worktree` in the stamps (0.5; H3-D87); the sweep at every build and refresh
and the removal on the runner's call (0.25); valueless entries in `configText`, `parseListing` and the read-back, and `core.bare` for a
bare location (0.25; H3-D88, H3-D95). Tests `profilePerGitDirectoryNamesAndLinks` (two worktrees and the main checkout get three `S`
with the same links and their own keys; an admin directory named `main` does not collide), `worktreeConfigCarriedOnlyWithTheExtension`,
`recreatedAdminDirectoryRebuildsItsProfile`, `sweepRemovesProfilesOfVanishedWorktrees`, `valuelessEntryWrittenAsBareName`,
`listingKeepsValuelessDistinctFromEmpty`, `bareLocationConfigSaysBare`. **The freeze decisions add 0.1** (R1 is 5.6): the builder
takes the admin directory's name from the `<C>/worktrees` listing, the entry whose identity equals `HostGitLocationIdentity.admin`, for
the name of `S` and for the sweep, never from the pointer's spelling (H3-D98; inside the 0.5 above); and at launch, under each actor,
every `<dataRoot>/host-git/<h>` whose `h` is no recorded common directory's hash is removed by the sweep's descriptor removal
(H3-D99; 0.1). Tests: `profilePerGitDirectoryNamesAndLinks` adds a pointer that differs in case from the listed name (one `S`, not
rebuilt at every call, not swept), and `launchSweepRemovesProfilesOfUnrecordedCommonDirectories` (a recorded `h` stays; an unrecorded
one goes with its `S` folders; a link inside it is removed as an entry; **a folder under the SDK's root `<dataRoot>/host-git/sdk` survives the sweep**, H3-D117). **The dispatch check adds no size to R1** (H3-D104 to
H3-D106): the declarations it writes against are now frozen. The builder takes the name with R6's
`HostGitProfile.listedAdminDirectoryName` and the path with the pure `profileDirectory(commonDirectory:adminDirectoryName:dataRoot:)`
(the work of H3-D98, already in R1's 0.5); the per-`C` actor it already had to write is declared as `HostGitRepositoryLock`, in R1's
file; and the launch sweep it already had to write (0.1) is `HostGitReadRepository.sweepUnrecordedRepositories(dataRoot:)`, called
once by `HostGitLaunchRecovery.run`; it does not sweep the SDK root's folders (H3-D117). `launchSweepRemovesProfilesOfUnrecordedCommonDirectories`
adds that `global`, `journal`, `replay`, `index` and `sdk` are never touched.

**R2: the runner hook (1.75 days after step 0b, 1.25 before it, 0.75 before the third review; inside part D's region of `GitRunner.swift`, written by D's writer).** Step 4 of 3.1 in
`prepareSpawn` for every call: `HostGitHardening.profileKind(of:hasLocation:)`, then for `.appOwned`
`HostGitReadRepository.readLocation(...)` (a failure throws `HostGitRefusal.profileUnavailable`, M11; this and R2's other refusals,
`partialCloneWrite` and `stashWithGitlink`, carry `HostGitNotices.repositoryHash`, and the lock is taken by
`HostGitProfile.repositoryKey`, H3-D118; `shallowWriteInProfile` gets the matched entry of `shallowWritingFlags`, H3-D119), the shallow-flag refusal, the
before-listings of `HostGitAfterCall`; and step 9's after-steps in the three spawn paths: the identity check for every profiled call,
the config replay (R6's pure functions, installed by `HostGitProfile.applyReplay` through a descriptor of `C`, never `git config
--file <C>/config`, as the third review's paragraph below says; H3-D72), the pointer fix-up after `worktree` subcommands, the
link check, the mapping of git's "clean filter '<d>' failed" or "smudge filter '<d>' failed" to M12, LOG18. Step 0's revision adds
0.5 (from 0.25). Tests in `GitRunnerHardeningTests.swift`: `everyNonInertCallGetsTheProfile`, `profileUnavailableRefusesBeforeSpawn`,
`replayRunsAfterSuccessOnly`, `fixUpRunsAfterWorktreeSubcommandsOnly`. **The third review adds 0.5**: the after-steps only after the
identity check passed, with `HostGitProfile.applyReplay` in place of `git config --file <C>/config`, and the fix-up of `fixUpPath`
only (items 3 and 4); the journal entry before a config-writing call and the per-`C` actor held from its before-listing to its
replay (S4, the rebuild should-change); the refusals before spawn of 3.1 step 4 (`refusedArgument`, M11b for staging verbs, M13, and
M14 (question i, answered a), which reads the index with K0's `GitIndexFile`); the nothing-staged check before
`commit` (chain 23). Tests `replaySkippedWhenIdentityCheckFailed`, `fixUpTouchesOnlyThePathPassed`,
`nothingStagedCommitNeverSpawnsCommit`, `stashWithGitlinkRefusedWithoutGitlinkRuns`,
`partialCloneWriteRefusedUpFrontOnlyWhenFetchCannotMatchPlainGit`, `stagingRefusedWhenExcludesFileOutside`,
`profileRefusesBranchRenamePruneAndRepair`. **Step 0b adds 0.5** (R2 is 1.75): the `commit` pre-check by `commitPrecheck`, the
pathspec form's `diff --quiet HEAD -- <paths>` in `runSpliced` batches, `--allow-empty` after it, and the refusal of the other
forms (0.25; H3-D89); `branch -d|-D` and the guessing `checkout`/`switch` on the config-writing list, the refusal of `worktree remove`
without `--force`, and the removal of a git directory's `S` after a successful `worktree remove --force` (0.25; S0-10, H3-D87,
H3-D90). Tests `pathspecCommitWithNothingToCommitNeverStartsSubmoduleChild` (real git, nvrsion's argv), `commitGetsAllowEmptyOnlyAfterPrecheck`,
`branchDeleteAndGuessingCheckoutAreJournaled`, `worktreeRemoveWithoutForceRefusedInProfile`. **The dispatch check adds no size to
R2** (H3-D104, H3-D105): the removal after `worktree remove --force` takes the listed name before the spawn
(`HostGitProfile.listedAdminDirectoryName` for `<path>`'s location, kept in `HostGitAfterCall.removedAdminDirectoryName`); the
journal entry records the `S` the call ran in; the repository lock is R1's `HostGitRepositoryLock`, taken after `readLocation`
returns; and a pending entry is completed before the next profiled call by R6's `HostGitLaunchRecovery.completePendingReplay`, the
function part J's launch call also uses. All of this was R2's work already; only the names are new.

**R3: the read scopes. Not built** (step 0's revision): every call gets the profile, so no function needs a scope; its 0.5 day is
removed, and `WorktreeManager.swift` and `NvrsionTrunk.swift` lose R3's regions (5.6). The table below is kept for the record.

| File | Region (not built) |
|---|---|
| `Sources/NucleicCore/Git/WorktreeManager.swift` | the bodies of `status(of:)` (491-503), `diff(of:_:)` (505-530), `unmergedFiles(of:into:)` (567-588), `shippableFiles(of:into:)` (589-606) and `blobSHAs(of:ref:paths:)` (607-620), each wrapped in `HostGitReadScope.run` |
| `Sources/NucleicCore/NvrsionTrunk.swift` | the bodies of `sessionDiffStat(root:trunkBranch:base:session:)` (862-906) and `sessionDiff(root:trunkBranch:base:session:)` (912-…), wrapped likewise (regions disjoint from part H's; S2) |

**R4: tests (4.0 days after step 0b; 3.25 before it; 2.75 before the third review).** Owns new `Tests/NucleicCoreTests/HostGitReadProfileTests.swift`. **Step 0's revision adds 1.5**: the
equivalence and failure-mode tests of 3.12.5's table (`writeProfileMatchesPlainGitAcrossRepositoryKinds` over the kinds and operations
there, `worktreeAddThroughProfileMatchesPlainGit`, the replay tests, `commonDirQueriesRunInPlainLocation`,
`crlfRepositoryCommitsIdentically`, `undefinedRepositoryFilterRefusesInsteadOfCommittingRaw`,
`objectFormatOrRefStorageChangeRebuildsProfile`, `shallowWritingFlagsRefusedInProfile`, `replacedLinkRebuildsProfile`, the two lock
tests, `profileRunsNoRepositoryProgramForAnyVerb`, `everyCarriedKeyHasAFixtureOrAReason`,
`repairThroughProfileLeavesCanonicalPointers`, `worktreeRemoveChildRunsNoRepositoryProgram`, `turnEndDiffFiresNoConfiguredHook`
(chain 25, with the decoy key when the test machine's git is 2.55 or later)); `writeVerbInsideScopeUsesNormalProfile` is dropped with
R3. Earlier tests: `readProfileRunsNoRepositoryProgram`
(fsmonitor and a filter in `<C>/config`, a filter assigned in `info/attributes`, fsmonitor in `config.worktree`: no marker runs for
the six turn-end commands, the lock-reconcile commands and the full diff); `readProfileOutputsMatchNormalProfile` (honest fixtures:
`autocrlf`, sparse checkout, `sha256` object format, split index, untracked cache, LFS with a fake git-lfs, a submodule, a shallow
clone, a global `core.autocrlf=input` with a CRLF copy of an LF file, a global `status.showUntrackedFiles=no`: identical output both
ways; S2 adds the last three, +0.25); `commondirSwapChangesOnlyRefs` (proves 3.5.4 for reads: no program runs);
`writeVerbInsideScopeUsesNormalProfile`. **The third review adds 0.5** (the first critic's S8 and M1, the second critic's items 7, 9,
10 and its addition to S8): `branchGuardsMatchPlainGitFromBothWorktreeKinds`, `branchRenameRefusedInProfile`,
`requiredMarkerNeverReachesReads`, `relativeWorktreesRepositoryKeepsTheProfile`, `inertQueryNeverFetches`,
`partialCloneLazyFetchThroughProfileMatchesPlainGit`, `excludesFileCopyMatchesPlainGit`, `everyDocumentedKeyIsClassified`, and the new
kinds of `writeProfileMatchesPlainGitAcrossRepositoryKinds` (a submodule with a moved and a dirty gitlink, `index.sparse`,
`core.sharedRepository=group`, rerere through the link, the excludes copy, `relativeWorktrees`, a partial clone with a reachable
promisor). **Step 0b adds 0.75** (R4 is 4.0): `sparseLinkedWorktreeMergeStaysInsideCone`, `perWorktreeIdentityStaysInItsWorktree`,
`configWriteFromLinkedWorktreeMatchesPlainGit` (the per-git-directory profile, H3-D87), `valuelessKeyStaysValueless` (H3-D88),
`bareLocationProfileStaysBare` (H3-D95), `honestResultKeysMatchPlainGit` (H3-D92), `worktreeRemoveRunsWithForceOnly` (replaces
`worktreeRemoveChildRunsNoRepositoryProgram`; H3-D90), and `everyDocumentedKeyIsClassified` rewritten against the matcher and the
documented-key fixture `Tests/NucleicCoreTests/Fixtures/git-config-keys.txt`, which part R6 generates and owns (its count is set
then; H3-D108); the comparison matrix gains the per-worktree kinds (a sparse linked worktree beside a full main
checkout, identity keys in one worktree's `config.worktree`) and a bare location. **The comparison matrix** these tests run against plain git, on the test machine's git and in the Linux pass on 2.39.5
and the newest release built from source: the repository kinds of 3.12.5 (the revision's seven, the first critic's 19, and the kinds
just named), each for the operations of 3.12.5 from the main checkout and from a linked worktree, plus the six turn-end reads with a
stat-dirty filtered file.

**R5: the LFS push through the app-owned directory (0.5 day, 0.25 before the third review; part I's writer, the `extension HostGitLFS` of 4.1 appended to
`HostGitLFS.swift` and tests appended to `HostGitLFSTests.swift`).** The push step's environment uses `GIT_COMMON_DIR=<S>`; the push
remote's `url`, `pushurl`, `lfsurl`, `lfspushurl`, `lfs.url`, `lfs.pushurl` and `url.*.insteadOf`/`pushInsteadOf` are in `S/config`
as data and `S/lfs` links to `<C>/lfs`, both written by R1 (H3-D51). Consumes A's types and R1's behaviour (not R1's declarations).
Test `lfsPushReadsNoRepositoryConfig` (a marker `lfs.customtransfer.x.path` with `lfs.standalonetransferagent=x` in `<C>/config` does
not run). **The third review adds 0.25** (the first critic's S7): the endpoint check of 3.11 before the push step. Tests
`lfsEndpointFileSchemeRefused` (a `file://` `lfs.url` in `.lfsconfig` and a carried `insteadOf` rewriting to a local path: no push,
LOG9 `endpoint`), `lfsEndpointHttpsSshHttpAllowed`. An endpoint refusal throws `HostGitRefusal.gitLFSMissing`, as a missing
git-lfs does (its text covers both, 3.10), and posts the `.lfsMissing` notice with `detail: "endpoint"`, from which part J's banner
takes M6's variant (H3-D119).

**R6: the profile's after-steps (4.25 days after the dispatch check, 4.0 after step 0b, 3.0 before it, 1.75 before the third review; step 0's revision).** Owns new `Sources/NucleicCore/Git/HostGitProfile.swift` (4.1:
`HostGitProfileKeys`, `HostGitSectionRename`, `HostGitReplayPlan`, `HostGitCommitPrecheck`, `HostGitProfile`, `HostGitReplayJournal`,
`HostGitLaunchRecovery`), new `Tests/NucleicCoreTests/HostGitProfileTests.swift` and, from the dispatch check, new
`Tests/NucleicCoreTests/Fixtures/git-config-keys.txt`. Consumes part A, B's `checkCommonDirectoryChildren`, `linkFreePath`,
`identity(of:)` and `checkWorkTree` (the last two for `HostGitLaunchRecovery.run`), and R1's
`HostGitRepositoryLock` and `sweepUnrecordedRepositories` (all compiled as stubs by wave 0). Provides the key
lists to R1 and the pure replay and fix-up to R2. Sizes: the two key lists from S0-14 with their comments (0.5), the replay (0.5), the
fix-up with the `config.worktree` copy (0.5), tests (0.25). Tests (pure, plus real git for the fix-up): `replayChangesOnlyCarriedKeys`,
`replayNeverWritesKeysOutsideCarried`, `replayRemovesVanishedSubsection`, `replayKeepsMultiValuedOrder`,
`pointerFixUpRewritesOnlyPointersNamingS`, `fixUpCopiesFilteredWorktreeConfigIntoNewAdminDirectoryOnly`,
`shallowWritingFlagsListed`. **The third review adds 1.25** and a second new file, `Sources/NucleicCore/Git/HostGitDescriptorFiles.swift`
(4.1): `HostGitDescriptorFiles` and `HostGitWorktreeAdmin` (prune, admin-directory removal and the relocator's repair through
descriptors, 0.5; the first critic's M2 and M3); `fixUpWorktree(location:profile:path:trust:)` in place of `fixUpWorktrees` (0.25;
M3, the second critic's item 3); `replayPlan`, the rename-section and `applyReplay` (0.25; M4, items 4 and 5); `HostGitReplayJournal`
(0.25; S4); `refusedArgument`, `irrelevant` and the timeout cap. `replayRemovesVanishedSubsection` becomes
`replayRemovesSubsectionOnlyForRemoveAndDelete`. New tests (real git where marked): `pruneNeverFollowsALinkedWorktreesDirectory` (real
git: `<C>/worktrees` a link to a folder holding two folders; the app's prune removes nothing outside, and step 5a refuses first),
`pruneRemovesOnlyTheStaleEntryForItsPath`, `removeAdminDirectoryAcceptsOneComponentOnly`, `fixUpOnlyTouchesThePathItPassed` (an
agent-written admin directory whose `gitdir` names another folder: nothing written there), `fixUpRefusesALinkedParent`,
`replayNeverWritesThroughALinkedConfig` (real git: `<C>/config` a link to a fake `HOME`'s `.gitconfig`; the replay
gives up (LOG18 `replay=lost`), the `.gitconfig` is unchanged, and the link is left as it was), `replayWaitsForAHeldConfigLock`,
`remoteRenameKeepsUncarriedKeys` (real git: `remote rename old new` with `remote.old.proxy` and `remote.old.skipFetchAll` set; after
the replay both are under `remote.new`, as plain git leaves them), `replayCompletesAfterCrash`,
`fixUpRunsForRecordedWorktreesAtLaunch`, `descriptorWritesNeverFollowALink`. **Step 0b adds 1.0** (R6 is 4.0): the matcher (0.25;
H3-D91); the three lists completed and written in its notation, `userFilesOnly`, the honest-result keys and the unlisted keys of S0-14
classified by group with their reasons (0.5; H3-D92 to H3-D94); `commitPrecheck`, `profileDirectory`, `removeProfile` and `sweep`,
`HostGitWorktreeAdmin` removing the `S` of what it removes, the replay's valueless rule, and the fix-up's `config.worktree` filter
(`core.bare` only where `true`) from the calling git directory (0.25; H3-D87 to H3-D89). Tests `matcherFollowsGitCaseRules`,
`sectionWidePatternsMatchEveryKeyOfTheSection` (`hook.<n>.command`, `filter.<d>.clean`, `gpg.ssh.program`, `includeif.<c>.path`,
`receive.fsck.<id>`, `lfs.extension.<n>.clean` are never carried), `neverCarriedWinsOverCarried`, `keyInNeitherListIsNotCarried`,
`commitPrecheckForEveryAppCommitForm`, `profileRemovedWithItsAdminDirectory`, `replayAppendsValuelessOrGivesUp`,
`fixUpDropsOnlyTrueCoreBare`. **The dispatch check adds 0.25** (R6 is 4.25; H3-D108): R6 owns the documented-key fixture
`Tests/NucleicCoreTests/Fixtures/git-config-keys.txt` and generates it (3.12.2): in a Linux scratch container, git at the newest
2.56.x release built from source (about 15 minutes, as step 0b built it), `git help --config`, normalised and sorted, a header naming
the version, the command, the date and the counts, committed as text; the lists are then written against it (their classification
was already R6's 0.5; what is new is producing the fixture, which no part owned and step 0b's report did not reproduce). This is the
one place a writer runs a program: a git build and a listing in a scratch container, never a build or test of the product (5.9,
rule 1). The other declarations the dispatch check adds to R6's two files carry no size: `repositoryKey`, the split of
`profileDirectory` with `listedAdminDirectoryName`, `fixUpWorktreeAtLaunch`, `HostGitReplayJournal`'s `profileDirectory`, and
`HostGitLaunchRecovery` name work 3.12.2 and 3.12.4 already gave R6 (the journal's replay at launch and the launch fix-up, sized with
the journal, 0.25), and `HostGitDescriptorFiles.openOrCreateDirectory` is four lines beside `openDirectory(named:in:)` (H3-D104,
H3-D105, H3-D109). Tests `profileDirectoryIsPathArithmeticOnly`, `listedNameMatchedByIdentity` (a pointer spelled in another case
finds the listed name; a swapped entry throws), `launchFixUpRewritesAPointerNamingAnySOfItsRepository`. From H3-D118,
`repositoryKey` is also `HostGitQuarantine`'s key, and `refusedArgument(in:)` returns an entry of its own fixed table, never a
caller's byte (H3-D119); test `repositoryKeyExtendsTheLogHash` (for several paths, the key's first 8 digits equal
`HostGitNotices.repositoryHash` of the same string; no size).

**R7: the app's call sites of the descriptor-based worktree administration (1.25 days after the dispatch check, 1.0 after step 0b, 0.5 before it; new, third review).** Owns, in
`Sources/NucleicCore/Git/WorktreeManager.swift`, the functions `removeWorktree(…)` (1628-…: its `worktree prune` at 1812 and its
`removeItem(atPath: adminDir)` at 1797 at `bc51b9825`, with the `locked` check by path just above it), `restore(_:in:)` (1932-…: the prune at 1937) and `reconcile(_:expected:)` (1970-…:
the prune at 1985, which becomes one `HostGitWorktreeAdmin.prune(location:path:dataRoot:)` per listed worktree whose path no longer exists);
and in `Sources/NucleicCore/Git/ProjectRelocator.swift` the function `repairGit(newRoot:worktreePaths:)` (312-315): its
`worktree repair` and `worktree prune` become `HostGitWorktreeAdmin.repair(location:worktreePath:trust:)` for each path, with the
location of `newRoot` resolved inside the caller's pending scope (3.2; the signature is unchanged, so part J's call at
`AppStore.swift:8567` is unchanged). Consumes R6's and B's declarations. Tests (new `Tests/NucleicCoreTests/HostGitWorktreeAdminCallSiteTests.swift`,
real git): `relocatorRepairNeverWritesOutsideRecordedWorktrees` (an agent-written admin directory naming a folder outside: no `.git`
appears there), `relocatorRepairMatchesGitRepairForHonestMove` (the moved worktrees' `.git` and `gitdir` files equal what
`git worktree repair` writes, and `verify` passes), `removeWorktreeNeverDeletesOutsideTheRepository`, `reconcilePrunesOnlyStaleEntries`.
`WorktreeManager.swift` now has two writers, divided by function (5.9). **Step 0b adds 0.5** (R7 is 1.0) and a third file,
`Sources/NucleicCore/Git/GitPromotionSafety.swift`, which no other part touches: in it, `removeWorkspace(…)` (742-…: the
`removeItem(atPath: admin)` at 762 becomes `HostGitWorktreeAdmin.removeAdminDirectory`) and, in `begin(_:)` (331-…), only the
legacy-workspace adoption's `worktree remove` at 352; in `WorktreeManager.removeWorktree`, the reclaim's `worktree remove` at 1764 and
the plain removal at 1804. Each of the three removals becomes `GitOperationSafety.probe` in the worktree, then `worktree remove
--force` only when the probe found it settled and clean (and, for the reclaim, at the committed head, as today), else a failure with
git's own wording (3.12.4; H3-D90). In the reclaim this means: the plain attempt at 1764 goes, and the probe and the forced
removal it already makes after a refusal (1768-1775 at `bc51b9825`) become its only removal. Tests
`removalProbesThenForcesAndNeverStartsGitsCheck` (a fake git records that no `worktree remove` without `--force` is spawned and that
a dirty worktree is not removed), `promotionWorkspaceRemovalNeverDeletesOutside` (an agent-written `gitdir` back-link naming a folder
outside: nothing outside is removed).

**The dispatch check adds 0.25** (R7 is 1.25; H3-D109): `GitWorktreeManager.excludeNucleicDir(inRepoRoot:worktreeBase:)` (444-469 at
`bc51b9825`, its doc comment from 440; called only by `create`, with `try?`), which no part owned. It reads `<C>/info/exclude` with
`String(contentsOfFile:)`, which follows a link and blocks on a FIFO, and creates `info` and writes `exclude` by path, inside a `C`
an agent can write. R7 changes it by the rules of its other sites: the location of `root` from `HostGitLocationResolver.resolve` (in
place of the `rev-parse --git-common-dir` probe) with its identity; `C` opened with `HostGitDescriptorFiles.openDirectory(_:expected:
identity.common)`; `info` with `openOrCreateDirectory(named: "info", in:, mode: 0o755)`; `exclude` read with
`readRegularFile(named:in:limit: 65536)` (absent is empty) and written with `replaceFile(named:in:contents:)`. A refusal or failure
leaves the exclude as it was, as `try?` does today (the only cost is `.nucleic/` listed as untracked). Test
`excludeNucleicDirNeverWritesThroughALink` (in `HostGitWorktreeAdminCallSiteTests.swift`: `info` replaced by a link to a scratch
folder, and `info/exclude` as a link or a FIFO: nothing written outside, nothing blocks, the honest case still adds `.nucleic/`).

**R8: the SDK's profile (4.25 days after the freeze decisions, 4.0 after step 0b, 3.0 before it, 2.5 before the third review; step 0's revision).** Owns new `hydrangea/Sources/HydrangeaCore/Support/HostGitProfile.swift`
(4.2) and new `hydrangea/Tests/HydrangeaCoreTests/HostGitProfileTests.swift`. Consumes nothing from the app; E's preludes call it.
Sizes: the builder with the same layout and lists and the root rule (1.0), the selection and environment in `prepare`'s profile path
(0.25), the replay and fix-up copies (0.5), tests (0.75). Tests: `sdkProfileRunsNoRepositoryProgram` (snapshot capture, restore's
`read-tree -u -m`, lane `worktree add --no-checkout`, transfer `worktree add`, materialisation `remote add`, with the hostile
repository), `sdkProfileMatchesPlainGitForSnapshotTrees` (the snapshot's trees and refs equal a plain run's, on the kinds of 3.12.5),
`rootFromAugmenterOnly` (a value in the process or call environment is ignored), `emptyRootRefuses`, `tempRootOwnerChecked`,
`materializationRemoteAddReplayed`, `laneWorktreePointerFixedUp`, `testCarriesRepositoryFiltersOnlyInDebug`. **The third review
adds 0.5**: the SDK copies of the app's third-review rules in its own file (`S/HEAD` as a link, step 5a in the builder, the escaping
and read-back, the descriptor-based replay and fix-up, `refusedArgument`, `HostGitSDKWorktreeAdmin`); and the SDK's prune call sites,
which no other part touches: `HydrangeaNodeLanes.swift` `removeStagedTree(_:_:)` (9163-…: the prune at 9192 and the
`removeItem(atPath: admin)` above it), `HydrangeaLaneAdoption.swift` `detach(_:repo:)` (246-…: 254 and the removal above it), and
`LaneWorktree.swift` `attach(_:repo:base:name:)` (64-…: 86), `remove(_:repo:)` (167-…: 176) and `unlink(_:repo:)` (197-…: 203),
each becoming `HostGitSDKWorktreeAdmin.prune(commonDirectory:path:profileRoot:)` or `removeAdminDirectory(commonDirectory:named:profileRoot:)`. Tests
`sdkPruneNeverFollowsALinkedWorktreesDirectory`, `laneRemovalNeverDeletesOutsideTheRepository`, `sdkReplayNeverWritesThroughALinkedConfig`,
`sdkReplayGivesUpWhenCommonIdentityDiffers` (`applyReplay` called with the `lstat` identity of another folder installs nothing and
returns false; with the identity of `C` it installs the replay), `sdkBuiltConfigRoundTripsExactly`; `rootFromAugmenterOnly` also proves the first critic's N4 (a value in the call's environment, which
`LoginShellPATH.augment` copies into the augmenter's input, is not taken as the root unless the app's closure set it). **Step 0b
adds 1.0** (R8 is 4.0): the SDK's copies of the per-git-directory layout, its lifecycle and sweep (0.25), of valueless entries,
`core.bare`, the matcher and the completed lists, and of `config`'s read forms as the only inert ones (0.25); and three more regions
of `LaneWorktree.swift`, which no other part touches: `dropStaleEntries(at:repo:keeping:)` (184-…: the removal at 189) and
`unlink(_:repo:)` (197-…: the removal at 200, beside the prune R8 already owns) become `HostGitSDKWorktreeAdmin.removeAdminDirectory`,
and `pointAdmin(_:at:)` (336-340), called by `move(_:to:beforeRepoint:)` (143), `clearMovingLock(_:)` (157) and `attach` (84; the
dispatch check found this third caller, in a function R8 already owns), becomes `HostGitSDKWorktreeAdmin.writeGitdir`, with no
public signature changed (0.25); tests (0.25):
`sdkProfilePerGitDirectory`, `sdkValuelessAndBareRoundTrip`, `laneStaleEntriesRemovedOnlyUnderWorktrees`,
`lanePointAdminNeverWritesOutsideWorktrees` (a lane `.git` naming a folder outside any `worktrees` folder: nothing written there),
`sdkRefusesEveryCommitFormButAllowEmpty`. **The freeze decisions add 0.25** (R8 is 4.25; H3-D100): the five `locked`-file sites of
`LaneWorktree.swift` (`move`'s creation at 130-136 and its `defer`, `clearMovingLock` 158, `remove` 169 and 175, `unlock` 298) go
through two more `HostGitSDKWorktreeAdmin` functions that create and remove `locked` only in a direct child of a checked
`<C>/worktrees`, by descriptor, with the registry check that `unlink` has (the admin directory must be a registry entry of that
common directory); no public signature changes. Test `laneLockedFileNeverTouchesOutsideWorktrees` (a lane `.git` naming a folder
outside any `worktrees` folder, or an unregistered entry: nothing created, nothing removed, a directory called `locked` included).
**The dispatch check adds no size to R8** (H3-D104, H3-D107, H3-D114): the two functions are
`HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory:named:contents:)` and `removeLockedFile(commonDirectory:named:)` (4.2; each
call site derives `commonDirectory` and `name` from the lane's admin directory lexically, as for `writeGitdir`, and `move` passes
`movingLockReason` followed by a newline as the contents, as `LaneWorktree.swift:133` writes it today); the SDK's builder takes the admin directory's name from the listing by identity
(`listedAdminDirectoryName`, with the pure `profilePath`), as H3-D98 does in the app, inside R8's 0.25 for the per-git-directory
layout; and `HostGitSDKProfile.userFilesOnly` joins the lists R8 copies, inside its 0.25 for the lists.

Option R as first decided: 4.75 written days (R1 2.5 + R2 0.25 + R3 0.5 + R4 1.25 + R5 0.25), 0.25 more integration, 0.75 review:
5.75 engineer-days. **After step 0's revision:** R1 4.0 + R2 0.75 + R4 2.75 + R5 0.25 + R6 1.75 + R8 2.5 = **12.0 written**, with
integration 0.25 + 0.5 = 0.75 and review 0.75 + 1.0 = 1.75 (a security reviewer on R1, R6 and R8): **14.5 engineer-days**. **After
the third review:** R1 4.5 + R2 1.25 + R4 3.25 + R5 0.5 + R6 3.0 + R7 0.5 + R8 3.0 = **16.0 written** (+4.0), integration 0.75,
review 1.75 + 0.5 = 2.25 (the security reviewer also reads the descriptor writes of R6, R7 and R8): **19.0 engineer-days**. **After
step 0b:** R1 5.5 + R2 1.75 + R4 4.0 + R5 0.5 + R6 4.0 + R7 1.0 + R8 4.0 = **20.75 written** (+4.75), integration 0.75, review
2.25 + 0.25 = 2.5 (the security reviewer also reads the per-git-directory lifecycle, the matcher and lists, and the new descriptor
sites of R7 and R8): **24.0 engineer-days**. **After the freeze decisions** (H3-D99, H3-D100): R1 5.6 + R8 4.25 with the others
unchanged = **21.1 written**, integration 0.75, review 2.5: **24.35 engineer-days**. **After the dispatch check** (H3-D108,
H3-D109): R6 4.25 + R7 1.25 with the others unchanged = **21.6 written**, integration 0.75, review 2.5: **24.85 engineer-days**.
Section 5.7 counts the changes to the other parts.

### 5.5 Landing 2 parts

**After step 0's revision (question h, recommended answer): landing 2 is part N only**, 0.5 written, 0.25 freeze and integration,
0.25 review: **1.0 engineer-day**, dispatched after H2 with the rest of H1. Part N's helper drops quarantined items only (there is no
config verdict to consult), so its test `refusedSessionNotCapturable` and `refusedProjectNotConverged` are dropped and
`quarantinedItemsDropped` and `cleanItemsPassThrough` stay. Parts K, L, M and O below are built only under alternative b or c of
question h (not chosen: owner, 2026-11-16); they are kept as written.

Dispatched after H2, with the rest of H1. Its freeze covers part K's declarations (4.1, landing 2 block), the closed list key by
key, and the parser's grammar.

**Part K: parser, policy and check (5.0 days).** Owns new `Sources/NucleicCore/Git/GitConfigFileParser.swift`,
`HostGitConfigPolicy.swift`, `HostGitRepositoryGuard.swift`; `HostGitTypes.swift`, the `HostGitRefusal` enum only (the new case);
new tests `GitConfigFileParserTests.swift`, `HostGitConfigPolicyTests.swift`, `HostGitRepositoryGuardTests.swift`,
`HostGitRepositoryGuardGitTests.swift`. Parser tests (one per construct of 3.9.2): `oneLineSectionAndKey`, `crlfLineEnds`,
`nulInComment`, `subsectionComparedByteForByte`, `escapedSubsection`, `legacyDottedSubsectionLowercased`,
`continuationSwallowsSection`, `byteOrderMarkRefused`, `malformedFailsClosed`. Policy: `lfsAllowedOtherFiltersRefused`,
`hookRefusedForHookFiringOnly`, `unsetEnvVarsRefused`, `urlScopedFileKeysRefusedForNetwork`, `aliasNonBuiltinRefusedBuiltinAllowed`,
`mergeDriverRefusedOnlyForMerging`, `pinnedKeysAllowedWhateverValue`, `unknownKeyInGitSectionRefused`,
`thirdPartySectionAllowedWithinCeiling`, `unknownSectionRefusedAboveCeilingForHookFiring`, `unknownSectionAllowedAboveCeilingForReads`
(owner answer g, H3-D50; no size change: one condition and its test), `bangSubmoduleUpdateRefused`,
`lfsTransferAgentRefusedCaseInsensitive`, `emptyPinsForEverySeenName`, `tooManyNamesRefuses`. Check:
`includeChainFollowedAndLimited`, `includeIfScannedWhateverCondition`, `globalIncludeIntoAgentRootScanned`,
`configFifoRefusedWithoutBlocking`, `stampsDetectRewrite`, `tamperFeedsLandingOneQuarantine`; `submoduleIgnorePinnedForEveryName`
(names from `<C>/config` and `.gitmodules`; chain 23); `strictModeFollowsTheGitThatRuns` (S5). Real git:
`refusedFilterNeverRuns` (a marker clean filter under the turn-end commands), `refusedMergeDriverNeverRuns`,
`refusedMergeDriverNeverRunsForMergeTree` (M5), `refusedConfigHookNeverRuns` (when a git of 2.54 or later is found),
`cleanRepositoryRunsUnchanged`. Part K stays at 5.0: reading `.gitmodules` for the submodule pins and taking the executable (+0.25)
are offset by the quarantine now built in landing 1 (−0.25).

**Part L: the runner step (0.75 day).** `GitRunner.swift`: inside `prepareSpawn`, step 5 of 3.1 (`admit`, the ticket's
`extraPins` passed to `prepare`); the after-call `settle` in the three spawn paths, beside part D's after-call check. Tests in
`GitRunnerHardeningTests.swift`, appended: `configRefusalThrowsBeforeSpawn`, `tamperDuringCallDetected` (a fake git that rewrites
the config while it runs).

**Part M: ship staging (0.25 day).** `WorktreeManager.swift`: `finalize(_:commit:onCommit:)` (760-781) and `finalizeForShip`
(782-…), before `GeneratedOutputGuard.stageAll(…, git: HydrangeaCore.GitRunner(…))` (inside part K0's staging scope): refuse when
`HostGitRepositoryGuard.verdict(forWorkTree:verbClass: .hookFiring, executable:)`, with the SDK runner's git, is not empty. Test (new
`WorktreeManagerGuardTests.swift`): `finalizeRefusesUnknownFilterAndMarkerDoesNotRun`.

**Part N: the Hydrangea data-source gate (0.5 day).** `AppStore+HydrangeaNode.swift`: `capturableSessions()` (1746-1749) and
`projectInputs()` (1750-…), plus a small helper `static func hostGitAdmissible<T>(_ items: [T], workTree: (T) -> String?) -> [T]`
in that region; `AppStore+ProjectConvergence.swift`: `convergenceProjects()` (24-…). The helper also drops items whose repository
is quarantined (3.10). New `HydrangeaHostGitGateTests.swift`: `refusedSessionNotCapturable`, `refusedProjectNotConverged`,
`quarantinedItemsDropped`, `cleanItemsPassThrough`.

**Part O: notice texts (0.25 day).** `AppStore+HostGit.swift`: an extension appended after part J's text with M1, M2 and M5's
quarantine wording; tests appended to `AppStoreHostGitTests.swift`. `AppStore.swift` is not edited in landing 2.

### 5.6 Write-scope overview

Landing 1's own write scopes, every part included, are checked for overlap in section 5.9; this table adds landing 2.

| File | Landing 1 | Landing 1, option R's parts | Landing 2 |
|---|---|---|---|
| `Sources/NucleicCore/Git/GitRunner.swift` | D (with e7's line) | R2 (inside D's region, same writer; step 4 and the after-steps) | L only under alternative b or c |
| `hydrangea/Sources/HydrangeaCore/Support/GitRunner.swift` | E (with the calls into R8) | — | — |
| `Sources/NucleicCore/AppStore.swift` | J only: 694-699, 4447, 6445, 6531-6539, 7021-7022, 8372-8448, 8567-8568, 9692-9696 (re-read at `e3a1888e4`: unchanged; P1's committed hunks are at 33577-33705, in `SyncHostBridge`) | — | — |
| `Sources/NucleicCore/AppStore+GitRecovery.swift` | J (229-240, with the third review's launch call for pending replays) | — | — |
| `Sources/NucleicCore/AppStore+HostGit.swift` | J (new) | — | O only under alternative b or c |
| `Sources/NucleicCore/AppStore+HydrangeaGate.swift` | G (404-414) | — | — |
| `Sources/NucleicCore/AppStore+HydrangeaNode.swift`, `AppStore+ProjectConvergence.swift` | — | — | N |
| `Sources/NucleicCore/SessionController.swift` | G (713-720 only) | — | — |
| `Sources/NucleicCore/Runtime/NucleicPlatformTools.swift` | G (692-702, 2523-2525, 2570-2611) | — | — |
| `Sources/NucleicCore/Git/WorktreeManager.swift` | K0 (760-826) | R7 (third review: `removeWorktree`, `restore`, `reconcile`; step 0b: also `removeWorktree`'s two `worktree remove` calls; dispatch check: `excludeNucleicDir`, 440-469; R3 not built) | M only under alternative b or c |
| `Sources/NucleicCore/Git/ProjectRelocator.swift` | — | R7 (`repairGit`, third review) | — |
| `Sources/NucleicCore/Git/GitPromotionSafety.swift` | — | R7 (step 0b: `removeWorkspace`, and the `worktree remove` at 352 in `begin`) | — |
| `Sources/NucleicCore/NvrsionTrunk.swift` | H (commit argv; `land` and `recover` staging; third review: the prune in `ensureTrunk`) | — (R3 not built) | — |
| `Sources/NucleicCore/Git/HostGitDescriptorFiles.swift` | — | R6 (new, third review) | — |
| `hydrangea/Sources/HydrangeaNode/Convergence/HydrangeaNodeLanes.swift` (`removeStagedTree`), `hydrangea/Sources/HydrangeaConvergence/HydrangeaLaneAdoption.swift` (`detach`), `hydrangea/Sources/HydrangeaConvergence/LaneWorktree.swift` (`attach`, `remove`, `unlink`; step 0b: `dropStaleEntries`, `pointAdmin`, and its calls in `move` and `clearMovingLock`) | — | R8 (third review; step 0b) | — |
| `Sources/NucleicCore/Git/GitDirResolver.swift` | G | — | — |
| `Sources/NucleicCore/Git/HostGitTypes.swift` | A (with e7's fields and step 0's types) | — | K only under alternative b or c |
| `Sources/NucleicCore/Git/HostGitReadRepository.swift`, `HostGitProfile.swift` | — | R1, R6 (new) | — |
| `hydrangea/Sources/HydrangeaCore/Support/HostGitProfile.swift` | — | R8 (new) | — |
| `Sources/NucleicCore/Git/HostGitHardening.swift` | C (with e7's omission) | — | — |
| `Sources/NucleicCore/Git/HostGitLFS.swift` | I | R5 (appended, same writer) | — |
| `Sources/NucleicApp/Sheets.swift` | P (532-534) | — | — |
| `hydrangea/Sources/HydrangeaConvergence/ProjectConvergenceFollower.swift` | E (three argv) | — | — |
| `Tests/NucleicCoreTests/Support.swift` | D0 (the two traits' bodies, wave 1; H3-D120) | — | — |
| `Tests/NucleicCoreTests/NvrsionPromotionSafetyTests.swift` | H only (not D; second critic, S7) | — | — |
| the other existing test files step 0 lists | D (app: every `@Suite` line for T1 and T4; the five `SpawnArgumentLimitTests`, T2; one `WorktreeManagerTests` test, T5), E (hydrangea: every `@Suite` line of T4's twelve suite files; `LaneTestMesh.make`'s clone; two tests, T6) | — | — |
| `Tests/NucleicCoreTests/Fixtures/git-config-keys.txt` | — | R6 (new, generated; dispatch check) | — |
| every other file | new, one owner each | | |

**Wave 0 writes into these files before any part** (dispatch check, H3-D102): every new file of 4.1 and 4.2, and the new
declarations of `GitRunner.swift` (`prepareSpawn`), `SessionController.swift` (`vmShareRoots(for:)`) and `Support.swift` (the two
traits), as stubs, in one commit. From that commit on, each file or region belongs to the part this table names; the freeze worker
never edits it again.

### 5.7 Estimate

**After the decisions before wave 1 (2026-11-18; authoritative; H3-D120).** One new part, D0, the two app test traits' bodies and
one test (0.1, wave 1). D keeps its 3.0 (the bodies were a few lines inside it; not taken out). Nothing else changes: H3-D118,
H3-D119 and H3-D121 settle work already sized. **The arithmetic.** Written: 45.45 + 0.1 (D0) = **45.55**. Freeze and
integration **3.75**, review and fixes **5.0**, unchanged. **Landing 1 = 45.55 + 3.75 + 5.0 = 54.3** (54.30; was 54.20, +0.10).
Landing 2 **1.0**. **H3 = 54.3 + 1.0 = 55.3** (was 55.20); with H3-1 about 57.8. Writers' days by part: 44.7 + 0.1 = **44.8**; with
step 0 and step 0b (0.75), 45.55. **Calendar:** D0 is dispatched fifth at day 0 (after P), so B starts at 0.1 (→3.1), G at 3.1
(→4.6), I with R5 at 4.6 (→5.85) and R4 at 5.85 (→9.85); every other start below is unchanged, the last part still ends at 10.25
(D with R2), and the calendar stays about 12.0 working days of writing after wave 0, about 20 in all. The tables and figures below
are as they stood before this part.

**After the dispatch check (2026-11-16; authoritative until H3-D120, which adds 0.1 above).** The rows whose size changes; every other part is as after step 0b and the
freeze decisions (the next table and its arithmetic). H3-D116 records these sizes.

| Row | Before the dispatch check | After it | What grew, and why (section; decision) |
|---|---|---|---|
| Freeze (wave 0) | 1.5 (of freeze and integration's 3.25) | 2.0 | every new declaration of section 4 written as compiling stubs on both sides, one Mac compile of both packages, its own commit (about 0.75), less the key lists and fixture moved to R6 (about 0.25) (4, 5.3, 5.9; H3-D102) |
| K0 | 2.25 | 2.35 | the index lock, read and write-back through a descriptor of `GIT_DIR`, and one test (3.14; H3-D113) |
| R6 | 4.0 | 4.25 | the documented-key fixture, generated with git 2.56.x's own listing in a scratch container and committed (3.12.2; H3-D108) |
| R7 | 1.0 | 1.25 | `excludeNucleicDir` by descriptor, and one test (5.4; H3-D109) |

No other part changes. The new signatures (H3-D104 to H3-D107), `version`'s class (H3-D111), the `@Suite` rule and E's list (H3-D112),
the SDK's `userFilesOnly` (H3-D114) and the Windows branch (H3-D115) name or settle work that was already sized; each decision says
where. Review stays 5.0: the two new descriptor sites (K0's index, R7's exclude) are of the kind the security reviewer and review
angle 4 already read, as H3-D100's two functions added none.

**The arithmetic.** Written: 44.85 + 0.1 (K0) + 0.25 (R6) + 0.25 (R7) = **45.45**. Freeze and integration: 3.25 + 0.5 (the freeze as
code) = **3.75** (freeze 2.0, integration 1.75). Review and fixes: **5.0**, unchanged. **Landing 1 = 45.45 + 3.75 + 5.0 = 54.2**
(54.20; was 53.10, +1.10). Landing 2 unchanged at **1.0**. **H3 = 54.2 + 1.0 = 55.2** (was 54.1); with H3-1, about 57.7. The 1.10 is
the whole of the growth, none rounded away. The owner answered 8.4 (3) at 53.10 and 54.10; those figures and his answer stay as
they were (8.1, 8.4), and the growth is reported to him (H3-D116).

**Sum of the parts, as a check.** Writers' days by part (each writer with its shares): A 1.25 (with e7's A share), B 3.0, C 4.5
(with e7's C share), D with R2 4.75 (D 3.0 + R2 1.75; e7's D line inside D), E 3.25, F 0.75, G 1.5, H 0.75, I with R5 1.25 (0.75 +
0.5), J 1.75, K0 2.35, P 0.25, R1 5.6, R4 4.0, R6 4.25, R7 1.25, R8 4.25: **44.7**; with step 0 (0.5) and step 0b (0.25), both done,
**45.45**.

**Calendar** with at most five writers, after wave 0 (H3-D103). Wave 0 is one worker for about 2.0 working days (the freeze as
code, then the Mac compile and the commit). Then, dispatching in 5.9's order as slots free and with no part waiting for another's
declarations: A, E, R8, P and B start at once; C at day 0.25; R6 at 1.25; G at 3.0; K0 at 3.25; R1 at 4.25; I with R5 at 4.5; H at
4.75; R7 and D with R2 at 5.5; F at 5.6; R4 at 5.75. The last of them end at about day 9.75 (R4), 9.85 (R1) and **10.25 (D with R2,
5.5 + 4.75)**. Then the check of waves 1 to 4 with their suites and J (1.75): about **12.0 working days of writing** after wave 0.
Then about **6 of integration, review and fixes**. In all about **20 working days** from the start of wave 0. The earlier calendars
(21 after step 0b, 18.5 at the owner's answer to question h, 12 first told) did not count the freeze's days and gated each wave on
the last one's declarations; counted the same way, this one is about 18. So H2's start is no later than 8.4 (3) told the owner
(about nine working days after the first plan, 12 + 9 = 21; this calendar is about 20 with wave 0 counted).

**After step 0b (2026-11-16; superseded by the table above for the rows it lists).** The parts whose size changes, with what step 0b added to each; every other part is as
after the third review (the next table). Parts B, D, E, F, G, H, I, J, K0, P and R5 do not change: E gains one call into R8 after a
successful `worktree remove --force` (no size), F's parity tests compare the changed lists, matcher and naming through the tests they
already have, and J edits nothing new (`AppStore.swift` is untouched by step 0b's changes).

| Part | After the third review | After step 0b | What grew, and why (section; decision) |
|---|---|---|---|
| A | 0.75 | 1.0 | `HostGitKeyValue.value` optional and `HostGitConfigChange.values` `[String?]`, compiled by every consumer from wave 0's compile (4.1; H3-D88, H3-D102) |
| C | 4.0 | 4.25 | `config` inert only in its read forms; a valueless user entry passed as `-c <key>` (3.3, 3.6.1; H3-D96, H3-D88) |
| R1 | 4.5 | 5.5, then **5.6** | one `S` per git directory with its own keys, the include, the extension rule and its stamps (0.5); the sweep and removal (0.25); valueless entries and `core.bare` (0.25) (3.12.2; H3-D87, H3-D88, H3-D95); **then, at the freeze,** the name taken from the listing for a case-differing pointer (inside the 0.5 above) and the launch sweep of the folders of unrecorded common directories (0.1) (H3-D98, H3-D99) |
| R2 | 1.25 | 1.75 | the `commit` pre-check and `--allow-empty` for index and pathspec commits, the refusal of other forms (0.25); `branch -d\|-D` and the guessing `checkout` journaled, `worktree remove` without `--force` refused, the removed worktree's `S` removed (0.25) (3.12.4; H3-D89, H3-D90) |
| R4 | 3.25 | 4.0 | per-worktree, valueless, bare, honest-result-key and `worktree remove` tests; `everyDocumentedKeyIsClassified` against the matcher and the documented-key fixture (3.12.5) |
| R6 | 3.0 | 4.0 | the matcher (0.25); the completed lists, `userFilesOnly`, the honest-result keys and the unlisted documented keys classified (0.5); the pre-check function, the profile naming, removal and sweep, the replay's valueless rule and the fix-up's filter (0.25) (3.12.2, 3.12.4; H3-D87 to H3-D94) |
| R7 | 0.5 | 1.0 | `GitPromotionSafety.swift` (the removal at 762 and the `worktree remove` at 352) and `removeWorktree`'s two `worktree remove` calls, each probe-then-`--force` (3.12.4; H3-D90) |
| R8 | 3.0 | 4.0, then **4.25** | the SDK's copies of the per-git-directory layout and lifecycle (0.25) and of valueless entries, `core.bare`, the matcher, the lists and `config`'s read forms (0.25); `LaneWorktree`'s `dropStaleEntries`, `unlink` and `pointAdmin` by descriptor (0.25); tests (0.25) (3.12.4, 3.12.7); **then, at the freeze,** the five `locked`-file sites by descriptor with the registry check (0.25) (H3-D100) |

The two rows marked "then" carry the supervisor's decisions on open points 10.24 to 10.27 (H3-D98 to H3-D101, 2026-11-16). H3-D98 adds
no size (it fits inside R1's 0.5 for the per-git-directory name) and H3-D101 adds none (a sentence in 3.6.6); H3-D99 adds 0.1 to R1 and
H3-D100 adds 0.25 to R8. The arithmetic below gives the sizes before these decisions, then their effect.

**The arithmetic.** Written: 39.25 + 0.25 (A) + 0.25 (C) + 1.0 (R1) + 0.5 (R2) + 0.75 (R4) + 1.0 (R6) + 0.5 (R7) + 1.0 (R8) = 39.25 +
5.25 = **44.5**. Freeze and integration: 3.0 + 0.25 (the freeze re-reads the regions at the dispatch commit and freezes the changed
declarations, lists and fixture) = **3.25**. Review and fixes: 4.75 + 0.25 (the security reviewer also reads the per-git-directory
lifecycle, the matcher and lists, and R7's and R8's new descriptor sites) = **5.0**. **Landing 1 = 44.5 + 3.25 + 5.0 = 52.75** (was
47.0; +5.75). Landing 2 unchanged at **1.0**. **H3 = 52.75 + 1.0 = 53.75** (was 48.0); with H3-1, about 56.25. Of the +5.75, about
1.0 written would be needed by any design of 5.8 (the `commit` pre-check, which closes chain 23's commit form under every design, and
the four by-path admin-directory sites); the rest belongs to the profile (one `S` per git directory, valueless entries, the bare
location, the matcher and lists). **After the freeze decisions** (open points 10.24 to 10.27, decided as recommended on 2026-11-16,
H3-D98 to H3-D101): written 44.5 + 0.1 (R1, the launch sweep of unrecorded common directories, H3-D99) + 0.25 (R8, the five `locked`
sites, H3-D100) + 0 (H3-D98 inside R1's 0.5; H3-D101 a sentence) = **44.85**. Freeze and integration unchanged at **3.25**; review and
fixes unchanged at **5.0** (the security reviewer already reads R8's new descriptor sites, and these are two more functions of the
same kind). **Landing 1 = 44.85 + 3.25 + 5.0 = 53.1** (53.10; was 52.75, +0.35; 47.0 at the owner's answer to question h, +6.1).
Landing 2 unchanged at **1.0**. **H3 = 53.1 + 1.0 = 54.1** (was 53.75); with H3-1, about 56.6. The 0.35 is the whole of the growth,
none rounded away; 8.4 (3) still gives the owner's figures as put (52.75 and 53.75) and is left as it was.

**Calendar** as it stood after step 0b (superseded by the dispatch check's calendar above): with at most five writers, in the waves
of 5.9 as they then were: wave 3 ends about 7.35 working days in (R1 5.6 from about day 1.75); wave 4, D's writer with R2, **4.75**
(D 3.0 + R2 1.75; this paragraph and 5.9 printed "about 4.0", a slip the dispatch check corrected); wave 5, R4 4.0 the longest. That
is about **16.1 working days of writing** (7.35 + 4.75 + 4.0; printed as 15.25), then about **6 of integration, review and fixes**:
**about 22 working days** (printed as 21), against the 18.5 at the owner's answer to question h and the 12 the owner was first told.
H2 started about **10 working days later** than first planned by that calendar (printed as 9), about 3.5 later than at the answer to
question h (8.4).

**After the third review (question h, recommended answer; superseded by the table above for the parts it lists).** The parts whose
size changes, with the items that change them; every other part is as after step 0 (below).

| Part | After step 0 | After the third review | Items (section) |
|---|---|---|---|
| B | 2.75 | 3.0 | step 5a, `linkFreePath` (3.5.1; M2) |
| C | 3.75 | 4.0 | `rev-parse` split, row g, `GIT_OBJECT_DIRECTORY`, `GIT_NO_LAZY_FETCH` (3.3, 3.6; items 7, 10, S2) |
| E | 3.0 | 3.25 | the SDK runner's after-step calls, step 5a, the environment (3.12.7) |
| R1 | 4.0 | 4.5 | `S/HEAD` link, escaping and read-back, excludes rule, markers out, relative worktrees, refresh and two builders (3.12.2) |
| R2 | 0.75 | 1.25 | after-steps after the identity check, journal entry, refusals before spawn, chain 23's commit check and stash gate, partial clones (3.12.4) |
| R4 | 2.75 | 3.25 | the comparison matrix extended, guard and marker tests (3.12.5) |
| R5 | 0.25 | 0.5 | LFS endpoint check (3.11) |
| R6 | 1.75 | 3.0 | descriptor files, worktree administration, fix-up by path, replay plan and install, journal (3.12.4) |
| R7 | — | 0.5 | new: the app's prune and repair call sites (3.12.4) |
| R8 | 2.5 | 3.0 | the SDK's copies and its prune call sites (3.12.4, 3.12.7) |
| H | 0.75 | 0.75 | one prune call in `ensureTrunk`, no size |
| J | 1.75 | 1.75 | one launch call in `AppStore+GitRecovery.swift`, no size |

**The arithmetic.** Written: 34.5 + 0.25 (B) + 0.25 (C) + 0.25 (E) + 0.5 (R1) + 0.5 (R2) + 0.5 (R4) + 0.25 (R5) + 1.25 (R6) +
0.5 (R7) + 0.5 (R8) = 34.5 + 4.75 = **39.25**. Freeze and integration: 2.75 + 0.25 (the freeze of the new declarations and
messages) = **3.0**. Review and fixes: 4.25 + 0.5 (the security reviewer also reads the descriptor writes of R6, R7 and R8) =
**4.75**. **Landing 1 = 39.25 + 3.0 + 4.75 = 47.0** (was 41.5; +5.5). Landing 2 unchanged at **1.0**. **H3 = 47.0 + 1.0 = 48.0**
(was 42.5); with H3-1, about 50.5. The second critic estimated about +2.5 (landing 1 about 44) for its ten must-change items;
this plan's +5.5 also prices the should-change items of both critics (the journal, the two-builder and refresh rules, the LFS
endpoints, the comparison matrix, chain 23's narrowing, the SDK's after-steps and prune sites, about 2.0 written), the app's and the
SDK's prune and repair call sites, which neither critic sized (1.0 written), and 0.75 of freeze and review. The owner answered
question i with option a (the stash gate, M14), so R2's size includes it.

**Calendar** with at most five writers, in the waves of 5.9: wave 3 ends about 6.25 working days in (R1 4.5 from about day 1.75);
wave 4, D's writer with R2, about 3.5 (by these sizes 4.25, D 3.0 + R2 1.25: the same slip the dispatch check found in the step-0b
calendar; these figures are left as they were put to the owner); wave 5, R4 3.25 the longest. About **13 working days of writing**, then about **5.5 of
integration, review and fixes**: **about 18.5 working days**, against the 12 the owner was first told and the 16.5 of question h as
first put. H2 starts about **6.5 working days later** than first planned.

**After step 0 (question h, recommended answer; superseded by the table above for the parts it lists).** The parts whose size changes, with the reason; every other part is as in the
table below.

| Part | Before | After | Why (section) |
|---|---|---|---|
| step 0b | — | 0.25 | S0-10 to S0-14 (5.3) |
| C | 3.5 | 3.75 | inert queries, profile kind, pass-through, hook policy without refusal (3.1, 3.3, 3.4) |
| D | 2.0 | 3.0 | pass-through and `SpawnArgumentLimitTests` (T2 0.25), seam T1 (0.5), seam T5 (0.25) |
| E | 2.25 | 3.0 | SDK pass-through (T2 0.25), per-target traits and the corrected list (T4 0.25), seam T6 (0.25) |
| F | 0.5 | 0.75 | parity of the profile and the key lists |
| J | 1.5 | 1.75 | pending scopes for materialisation and safe-move, the SDK profile root (3.2, 3.12.7) |
| K0 | 2.0 | 2.25 | two-pass parse, lock retry (3.14) |
| R1 | 2.5 | 4.0 | the write layout, carried keys, markers, drivers, e7 keys, no fallback (3.12.2) |
| R2 | 0.25 | 0.75 | the profile for every call and the after-steps (3.1) |
| R3 | 0.5 | 0 | not built |
| R4 | 1.25 | 2.75 | equivalence and failure-mode tests (3.12.5) |
| R6 | — | 1.75 | new: key lists, replay, fix-up (3.12.4) |
| R8 | — | 2.5 | new: the SDK's profile (3.12.7) |

**The arithmetic.** Written: 24.25 + 0.25 (step 0b) + 0.25 (C) + 1.0 (D) + 0.75 (E) + 0.25 (F) + 0.25 (J) + 0.25 (K0) + 1.5 (R1) +
0.5 (R2) − 0.5 (R3) + 1.5 (R4) + 1.75 (R6) + 2.5 (R8) = 24.25 + 10.25 = **34.5**. Freeze and integration: 2.0 + 0.25 (freeze) + 0.5
(integration, the equivalence suites on two built gits) = **2.75**. Review and fixes: 3.25 + 1.0 (a security reviewer on R1, R6,
R8) = **4.25**. **Landing 1 = 34.5 + 2.75 + 4.25 = 41.5** (was 29.5; +12.0). Landing 2: part N 0.5 written, 0.25 freeze and
integration, 0.25 review = **1.0** (was 10.0; −9.0). **H3 = 41.5 + 1.0 = 42.5** (was 39.5; +3.0); with H3-1, about 45.0. 
**Calendar** with at most five writers, in the waves of 5.9. Landing 1: the freeze; A 0.75 with its compile check; then C 3.75 and
R1 4.0 side by side (R1 starts once C's and B's declarations are in, about a day after A), so wave 3 ends about 5.75 working days
in; D 3.0 (with R2) in wave 4; then R4 2.75, J 1.75 and F 0.75 in wave 5, where R4 is the longest. About **11.5 working days of
writing**, then about **5 of integration, review and fixes**: **about 16.5 working days**, against the 12 the owner was told. H2
starts about **4.5 working days later** than planned. Landing 2 is about one day after H2. Section 8.3's question h puts this to
the owner.

**Landing 1's final part list as decided before step 0** (kept; the deltas above apply; "provides" names what other parts
consume; tests are listed in full in 5.3, 5.4 and 3.6.6).

| Part | Files and regions | Consumes | Provides | Tests (file) | Size |
|---|---|---|---|---|---|
| step 0 | none (read-only; supervisor) | the tree at dispatch | facts S0-1 to S0-9 (5.3) | none | 0.5 |
| A | new `Git/HostGitTypes.swift` (4.1 first block) | `Project`, `SessionFileOpen.Identity` | every shared type | `HostGitTypesTests.swift` | 0.75 |
| B | new `Git/HostGitTrust.swift`, `Git/HostGitLocationResolver.swift` | A, `SessionFileOpen.readRegularFile`, `GitWorktreeManager.canonical` | `HostGitTrust`, `HostGitQuarantine`, `HostGitLocationResolver` | `HostGitLocationResolverTests.swift` | 2.75 |
| C | new `Git/HostGitHardening.swift`, `HostGitExecutables.swift`, `HostGitUserPrograms.swift`, `HostGitNotices.swift` | A, `GitCredentialPolicy.subcommand(of:)` | `prepare`, the pins, the executables, the user programs, the notices | `HostGitHardeningTests.swift`, `HostGitHardeningGitBehaviourTests.swift`, `HostGitExecutablesTests.swift`, `HostGitUserProgramsTests.swift`, `HostGitNoticesTests.swift` | 3.5 |
| D | `Git/GitRunner.swift` (`maxArguments`, `pointAtExecutable`, new `prepareSpawn`, the three preludes, after-call checks, LFS step); `Tests/NucleicCoreTests/Support.swift` (one trait appended); the `@Suite` lines of S0-6's app files | A, B, C, I with R5, R1 | hardened app runner; `.localGitTransport` | `GitRunnerHardeningTests.swift` | 2.0 |
| E | new `HydrangeaCore/Support/HostGitHardening.swift`; SDK `GitRunner.swift` (`pointAtExecutable`, three preludes); `ProjectConvergenceFollower.swift` (three argv); new `HostGitTestTraits.swift`; S0-6's hydrangea `@Suite` lines | nothing from the app | 4.2 | `hydrangea/Tests/HydrangeaCoreTests/HostGitHardeningTests.swift` | 2.25 |
| F | new `HostGitHardeningParityTests.swift` | the two public runners after D and E | the parity check of 4.3 | itself | 0.5 |
| G | new `Runtime/ScratchContainerMounts.swift`; `NucleicPlatformTools.swift` (692-702, 2523-2525, 2566-2612); `GitDirResolver.swift`; `AppStore+HydrangeaGate.swift` (404-414); `SessionController.swift` (713-720) | A, B | scratch mounts; `vmShareRoots(for:)` | `ScratchContainerMountsTests.swift`, `GitDirResolverTests.swift` (rewrite) | 1.5 |
| H | `NvrsionTrunk.swift` (`land`, `recover`, `trunkPromotionBody`, `commitSessionFiles`, new `trailerParagraph`); `NvrsionPromotionSafetyTests.swift` (394-408, and its `@Suite` line if S0-6 lists it) | K0 | trailers in the body; checked staging for nvrsion | `NvrsionTrailerParagraphTests.swift` | 0.75 |
| I | new `Git/HostGitLFS.swift` | A, C | `HostGitLFS` | `HostGitLFSTests.swift` | 0.75 |
| J | `AppStore.swift` (694-699, 6445, 6531-6539, 8372-8448, 9692-9696); `AppStore+GitRecovery.swift` (229-240); new `AppStore+HostGit.swift` | A, B, C | trust publication, pending scopes, notices | `AppStoreHostGitTests.swift` | 1.5 |
| K0 | new `Git/HostGitIndexGuard.swift`; `WorktreeManager.swift` (`finalize`, `finalizeForShip`, `commitStaged`: 760-826) | A, B | `HostGitStaging.withCheckedIndex`, `GitIndexFile` | `GitIndexFileTests.swift`, `HostGitStagingTests.swift` | 2.0 |
| R1 | new `Git/HostGitReadRepository.swift` | A, B, C | `HostGitReadScope`, `HostGitReadRepository` (with the remote URL keys and the `lfs` link) | `HostGitReadRepositoryTests.swift` | 2.5 |
| R2 | inside D's region of `GitRunner.swift` (D's writer) | R1 | step 4 of 3.1 | in `GitRunnerHardeningTests.swift` | 0.25 |
| R3 | `WorktreeManager.swift` (`status`, `diff`, `unmergedFiles`, `shippableFiles`, `blobSHAs`: 491-620); `NvrsionTrunk.swift` (`sessionDiffStat` 862-906, `sessionDiff` 912-…) | R1 | the read scopes | (in R4) | 0.5 |
| R4 | new `HostGitReadProfileTests.swift` | D, R1, R2, R3 | proof of option R | itself | 1.25 |
| R5 | appended to `HostGitLFS.swift` (I's writer) | A, R1's behaviour | the LFS push against `S` | appended to `HostGitLFSTests.swift` | 0.25 |
| e7 | A's writer: the two fields and the method in `HostGitTypes.swift`; C's writer: `prepare`'s omission in `HostGitHardening.swift`; D's writer: one line in `prepareSpawn` | A, C, D | the exemption of 3.6.6 | in `HostGitTypesTests.swift`, `HostGitHardeningTests.swift`, `HostGitHardeningGitBehaviourTests.swift`, `GitRunnerHardeningTests.swift` | 0.5 |
| P | `Sources/NucleicApp/Sheets.swift` (`ProjectSettingsSheet`, 532-534) | nothing | the pre-land hook's label (owner answer e5) | none | 0.25 |

Paths without a directory are under `Sources/NucleicCore/` (sources) or `Tests/NucleicCoreTests/` (tests), except E's. This table is
the record as first decided: its regions are superseded by 5.3 and 5.4 (part J, for one, has eight `AppStore.swift` regions in 5.3,
not the five listed here; dispatch check).

| | Parts | Written | Freeze, integration | Review and fixes | Total |
|---|---|---|---|---|---|
| Landing 1, the parts planned before the answers | step 0 0.5, A 0.75, B 2.75, C 3.5, D 2.0, E 2.25, F 0.5, G 1.5, H 0.75, I 0.75, J 1.5, K0 2.0 | 18.75 | 1.75 (freeze 0.75, integration 1.0) | 2.5 (a security reviewer on B, C, G, K0) | 23.0 |
| Landing 1, option R's parts (owner answers 0, b) | R1 2.5, R2 0.25, R3 0.5, R4 1.25, R5 0.25 | 4.75 | 0.25 | 0.75 | 5.75 |
| Landing 1, the e7 exemption (owner answer e7) | A's share 0.25, C's share 0.25 | 0.5 | — | — | 0.5 |
| Landing 1, the pre-land hook label (owner answer e5) | P 0.25 | 0.25 | — | — | 0.25 |
| **Landing 1 as decided** | | **24.25** | **2.0** | **3.25** | **29.5** |
| Landing 2 | K 5.0, L 0.75, M 0.25, N 0.5, O 0.25 | 6.75 | 1.25 | 2.0 (a security reviewer on K) | **10.0** |
| **H3** | | **31.0** | **3.25** | **5.25** | **39.5** |
| H3-1 (owner answer a; after landing 2; its own plan) | | | | | about 2.5 |

**The arithmetic, once.** Before the answers: landing 1 written 0.5 + 0.75 + 2.75 + 3.5 + 2.0 + 2.25 + 0.5 + 1.5 + 0.75 + 0.75 +
1.5 + 2.0 = 18.75, with 1.75 and 2.5, 23.0; option R written 2.5 + 0.25 + 0.5 + 1.25 + 0.25 = 4.75 (R1 2.25 and R5 0.5 before
H3-D51 moved 0.25 between them), with 0.25 and 0.75, 5.75; e7 0.5. After the answers, landing 1 written: 18.75 + 4.75 + 0.5 + 0.25
(part P, which the answer to e5 adds) = 24.25; freeze and integration 1.75 + 0.25 = 2.0; review and fixes 2.5 + 0.75 = 3.25;
landing 1 = 24.25 + 2.0 + 3.25 = 29.5 (equivalently 23.0 + 5.75 + 0.5 + 0.25). Landing 2: 5.0 + 0.75 + 0.25 + 0.5 + 0.25 = 6.75,
with 1.25 and 2.0, 10.0. H3: 29.5 + 10.0 = 39.5 (written 24.25 + 6.75 = 31.0). With H3-1, about 42.0.

**What changed with the second critic's items** (landing 1 was 13.0 written, 16.5 in all). Step 0 +0.25 (the wider survey, M1 and
M6); A +0.25 (M2, M3, S1, S3); B +1.25 (M2 0.5, M3 0.25, M6 0.25, S3 and S6 0.25); C +0.5 (M1, M5, S1, S4); D +0.5 (M6, M3, S6, S3);
E +0.25 (M2, S3); H +0.25 (M3, M4); J +0.5 (M6, S3); K0 +2.0 (M4, new); freeze +0.25; review +0.5 (K0). Written +5.75, in all +6.5.
The second critic estimated +2.5, or +4 with K0 at 1.5 days; the difference is K0 sized at 2.0 (the lock, the write-back and version
4), the fourth flow of M6, quarantine, the Apple shim and the test seams, which that estimate did not cost. Option R +0.5 (S2).
Landing 2 unchanged. **What changed with the owner's answers** (2026-11-16): option R's 5.75 and e7's 0.5 joined landing 1, as the
owner chose with these sizes in front of him; part P (0.25) is the label that answer e5 asks for "now", which no part carried before
(H3-D52); strict mode as answered (g) changes one condition in landing 2's part K and no size. The record says plans here grow in
review (H2's plan cites E1 at about twice its estimate), so 29.5 is a floor.

**Calendar** with at most five writers, in the waves of 5.9 (the sums above are engineer-days, not calendar). Landing 1: freeze,
A 0.75 with its compile check, C 3.75 (with e7's share; D, I, R1 and the rest are written alongside from the declarations), the
compile check of wave 3, then J 1.5 last, is about 7.5 working days of writing, then about 4 of integration, review and fixes:
**about 12 working days**, as section 8.1 put it to the owner. Landing 2: about 4 plus 2. H2's plan gives no calendar; at landing 1's
rate its 27 engineer-days take about 13 working days, **about three weeks**.

### 5.8 The automatic writes: what protects them, and what would remove the race

**After step 0: the three designs compared** (step 0's items 1 and 2, together). The promise to keep is "no repository-named program
runs for app git calls that need no user action; hooks never run", on every git the app can meet (3.4: Apple's for a Finder launch,
of a version not established for macOS 27; Homebrew's for a shell launch and usually for the SDK; Git for Windows or a bundled
MinGit on Windows; the distribution's on Linux).

**(i) An executable policy.** `HostGitExecutables` prefers a git older than 2.54 when one exists (on a Mac, Apple's, through
`xcrun --find git`, for both runners), and on any git of 2.54 or later, or of unknown version, refuses every call that can fire a
hook or write the index in the ordinary profile (the hook-firing class, porcelain `diff` against the work tree, `add --refresh`),
with M7 in the form of 3.10. *Closes:* everything landing 1 promised, on a git older than 2.54; on a newer git, by refusal. *What
stops for a user whose only git is 2.54 or later* (a Windows host; a Linux host on Fedora, Arch or any distribution that ships a
current git; a Mac whose developer tools ship 2.54 or later, which is not excluded for macOS 27, 3.4; a Mac without developer
tools whose user installed only Homebrew's git): every write, so the nvrsion per-edit commit, ship, autoship, push, open PR, new
chats (`worktree add`), "Convert to control", new and cloned Control projects (their seed commit), launch recovery of an interrupted
squash (`merge-tree`), and all 75 of the SDK's hook-firing calls (snapshots, restores, transfers, lane convergence,
materialisation); and the reads that write the index outside option R's scopes (the full diff on the phone, nvrsion's
`sessionDiffStat` and `sessionDiff`, the SDK's porcelain diffs). The turn-end counts keep working (option R). The app becomes
read-only on such a host. *Honest users with both gits* run Apple's 2.39-series git in place of their newer one: a repository using
reftable (git 2.45 and later) or another extension that git does not know is refused by git itself. *Cost:* about 1.0 engineer-day
(C 0.25 for the classifier change, the executable preference in both copies 0.5, M7's text and LOG15 0.25). *Landing 2:* unchanged
(10.0), and still racy. *Exposure kept:* none beyond landing 1 as decided, for as long as an older git exists; the whole product for
those without one.

**(ii) The app-owned profile for every call (what this revision recommends).** Option R's layout, extended to the automatic
writes, explicit actions, new chats and the SDK (3.12). *Closes:* every chain of section 2 except 19, chain 10's swap, chain 23
through the pre-land hook, on every git version (chain 23 through `stash push` with a gitlink is closed by the refusal, question i, answered a), without a race (5.2). *What honest users lose:* the repository's own
filters and merge drivers (commits of filtered files refused with M12, merges of driver-handled paths conflict), the repository's
own `http.*` keys, keys reached through a repository `include`, keys not on the carried list (git's default instead), repository
hooks (already lost by owner answer a). Nothing stops by version. *Cost:* +12.0 engineer-days on landing 1 (5.7: 29.5 to 41.5),
−9.0 on landing 2 (10.0 to 1.0), H3 +3.0 (39.5 to 42.5); after the third review landing 1 is 47.0 and H3 48.0, of which 1.75 every
design needs (the table below); after step 0b landing 1 is 52.75 and H3 53.75, of which about 1.0 more written every design needs
(5.7). The other rows of the table are kept as they were put to the owner and are not re-priced. *Landing 2:* reduced to part N; the check, its parser, its strict mode and
its race are not built. *Risk:* the profile is new code under every git call; 3.12.5's equivalence suite is what keeps it honest, and
a key missing from the carried list is never a program run; it can change how git writes or merges, and the keys whose absence would
change what is staged are copied or make writes unavailable (3.12.2).

**(iii) Per-name pins after reading the repository's config for hook names** (`-c hook.<name>.enabled=false` for every name
found, the step-0 case G that works). *Closes:* only the names present when the app read the file: one background process that
renames the config file between the read and git's own read wins (3.9.6), so it is racy by construction, and on 2.54.x it is the
only switch there is. *Cost:* about 0.5 day in landing 1 (a small reader of `hook.*` names, or landing 2's parser early). *When it
would still be useful:* as a second line in any profile that reads repository config while it can fire a hook, which under (ii) is
none (the inert queries fire nothing); under (i) or under landing 2 as first written it would narrow the 2.54.x and decoy windows,
not close them. It is not built (H3-D54).

| Design | Closes, git ≤2.53 | Closes, git ≥2.54 | Honest users lose | Landing 1 | Landing 2 | H3 |
|---|---|---|---|---|---|---|
| landing 1 as decided (for reference) | as promised | **not**: configured hooks run on chains 3, 4, 5, 6, 25, R1, R2 | repository hooks, ssh, helpers, signing (e7 aside) | 29.5 + 3.0 of step-0 fixes = 32.5; 34.25 with the third review's fixes that every design needs | 10.0 (racy) | 44.25 |
| (i) executable policy | as promised | by refusal: the app is read-only there | everything that writes, where only a new git exists; newer git features where an older one is preferred | 33.5; 35.25 with them | 10.0 (racy) | 45.25 |
| (ii) the profile for every call | everything but 19, 10's swap, 23 through `stash` with a gitlink (question i) | the same | repository filters and merge drivers, repository `http.*` and `mergeOptions`, include-only and unlisted keys, the cases of 3.12.2's list | 41.5; **47.0** after the third review; **52.75** after step 0b (5.7) | 1.0 | 48.0; 53.75 after step 0b |
| (iii) per-name pins | as decided | racily | as decided | 33.0; 34.75 with them | 10.0 | 44.75 |

**The third review's fixes that every design needs** (1.75 engineer-days: B's step 5a 0.25, the descriptor files and worktree
administration 0.5, R7's call sites 0.5, the SDK's prune sites 0.25, review 0.25). Chains 26 and 27 exist in today's app without
any profile (a host `worktree prune` through a linked `<C>/worktrees`; safe-move's host `worktree repair`), so designs (i) and (iii)
and landing 1 as decided must close them too. The profile-only items (the `S/HEAD` link, the replay's install, the escaping, the
markers, the inert-query split, the partial-clone refusal) apply only to (ii).

**Recommendation: (ii), in landing 1.** It is the only design that keeps the promise on every git the app can meet without making
the app read-only for anyone, it removes landing 2's race instead of narrowing it, and it costs H3 about 3.75 engineer-days more in
total than landing 1 as decided with the fixes every design needs (48.0 against 44.25). What it costs is time before H2 (about 6.5
working days against the first plan, about 5 against landing 1 as decided with those fixes) and the honest losses above, and both are product choices, so they go to
the owner as question h (8.3). A staged combination, (i) now and (ii) instead of landing 2, is the question's alternative b (not chosen: owner, 2026-11-16): cheaper
before H2, but read-only for every user without an older git until (ii) lands, and dependent on a fact this plan cannot establish
(Apple's git version on macOS 27).

The text below is the section as written before step 0; its "after landing 1" paragraph assumed pin b closes configured hooks on
2.55 and later, which step 0 disproved, and its W2 row is what (ii) builds in landing 1.

The automatic writes are the nvrsion per-edit commit (chain 3), snapshots (chain 4), autoship (chain 6) and convergence.

**After landing 1.** Race-free pins close every program named by a fixed key: all hooks from the hooks directory, configured
hooks on git 2.55 and later (refused on 2.54.x), fsmonitor, the signing programs and signing data, the transport programs (helpers,
ssh, askpass, `uploadpack`/`receivepack`, local remotes, `ext::`), `core.worktree`, the trailer command, external diff and
textconv, submodule recursion and the submodule children of 3.6.1, gc; part K0 closes the index entry outside the work tree
(chain 22) without a race, and part R5 closes `lfs.customtransfer.*` in the LFS push step (chain 21). Still open: clean, smudge
and process filters with agent-chosen names, merge drivers (including `merge-tree` in launch recovery and stash prediction, chain
24), a submodule's clean filter through a per-name `submodule.<name>.ignore=none` (chain 23), `lfs.extension.*` when git runs
git-lfs as a filter on a write (chain 20), URL-scoped cookie writes, configured hooks
for events newer than 2.56, the ref redirection of 3.5.4 (data), and the work tree renamed and replaced by a link in the window
(files outside the work tree copied into objects; detected and the commit skipped for app commits, not detected for snapshots;
closed by G5).

**After landing 2.** The config check refuses those settings deterministically when they are written and left in place. **The race
remains**: one background process can flip the config between the check and git's read, and git then runs the agent's program once
on the Mac, as the user (3.9.6). It is detected afterwards. The Hydrangea gate checks once per producer pass, a window of seconds.

**What would remove the race for writes** (outline; not designed here):

| Stage | What | Closes | Costs | Size |
|---|---|---|---|---|
| **W1** (= G2 in section 7) | run nvrsion's land, autoship's merge and commit, and the push inside the session's container | every repository-named program for those writes, by running them where the agent already runs code | the container must be up (an idle stop restarts it); signing with the user's own key (1Password, keychain) is impossible inside, so non-managed signing stops; the shared container is shared across projects; snapshots need a container exec in the SDK | 6-10 days |
| **W2** | run the automatic writes with option R's app-owned common directory: objects land in the real store through the link, the index in the real admin directory, refs through the `commondir` file; `S/config` carries the user identity and the remote URLs as copied data; no repository config, hooks or drivers are read. Not for verbs that write config (`worktree add`, remote management) | the execution race for nvrsion, autoship and (with an SDK seam) snapshots, without moving anything into the container | repository-local merge drivers and filters other than the user's LFS stop applying to app writes (landing 2 refuses them today anyway); the ref redirection remains; snapshots need either a new `public` SDK seam or an SDK-side copy of the builder (+1 to 2 days) | 4-6 days after option R |
| **W3** (= G3) | make `config`, `config.worktree`, `hooks/`, `info/` and the pointer files unwritable for the agent | everything above, the ref redirection, and F3 for the parts it covers | the agent's own `git config`, `git remote add`, `git lfs install`, husky's `prepare`; engine work | 4-8 days, engine-dependent |

W2 is the cheapest race-free route once option R exists, and it would make landing 2's check matter mainly for explicit actions;
the owner may want to weigh it against landing 2 when landing 2 is planned (open point 10.8).

### 5.9 Build order of landing 1

Written for the supervisor who dispatches landing 1 (H3-D53). The parts are those of 5.7's final table.

**Rules of the build** (rules 1, 4 and 6 revised by the dispatch check, H3-D102 and H3-D103).
1. **Edit-only writers.** A writer edits its files and does not compile or run tests. It writes against section 4's declarations,
   which wave 0 has compiled as stubs, and the facts step 0 gave it. One exception: part R6's writer generates the documented-key
   fixture with a git built in a Linux scratch container (3.12.2); that runs git, not the product.
2. **One integration worker** compiles on a Mac: the compile checks named below, between waves, and the integration of 5.3. A
   failure goes back to the writer of the part that owns the failing lines, never to another writer.
3. **At most five writers at once.** Parts are dispatched in the order the waves list them, each as a slot frees, whatever its wave
   (H3-D103; as first written, the parts of one wave in order as slots freed).
4. **No line has two owners.** Every file has one writer during waves 1 to 5, except `Sources/NucleicCore/Git/WorktreeManager.swift`,
   which parts K0 and R7 divide by function (the overlap table below; `Support.swift` is D0's alone, H3-D120); the table's other rows name files that one writer writes for
   several parts (D with R2 and e7, I with R5, A and C with e7, E for the SDK runner) or that only one part touches. Wave 0's freeze
   worker writes stubs into the new files and the new declarations' places before any part starts, and commits them; it never edits
   them again. A writer that needs a line outside its region asks the supervisor; it does not edit it.
5. **`Sources/NucleicCore/AppStore.swift` has exactly one writer in the landing, part J, and J works last** (wave 5), after the check
   of waves 1 to 4 (H3-D28, H3-D53).
6. **Stubs first, in wave 0.** Every new declaration of section 4 is written by wave 0 as a compiling stub (section 4's preamble), so
   no part is dispatched later because another part has not written its declarations. A part replaces the stubs it owns with
   bodies; no stub remains when it reports done. (As first written, each providing part wrote its own declarations first, which
   left parts of one wave waiting on each other, E and R8 among them.)
7. **Test helpers stay private.** `Tests/NucleicCoreTests` is one module: every helper in a new test file is `private`, `fileprivate`
   or nested in its suite type, so two parts' fixtures (each builds its own linked-worktree fixture and fake `git`) cannot collide.
   `GitTestSupport.swift` is read, not edited.
8. **Rolling checks** (dispatch check, H3-D103). The integration worker compiles each part when it reports done, and runs its suite
   once every part whose bodies that suite reaches is done (a stub reached by a test traps; that is a missing part, not a failure of
   the part under test, and a trap ends the whole test process, so only the suites whose prerequisites are done are run): A and D0
   at once; **every suite whose `@Suite` line names `.localGitTransport` or `.hostGitTestTrust` only after D0** (H3-D120; D0 is
   dispatched in wave 1 and takes 0.1 day, so in practice from the first rolling check on, and no suite can trap on a trait); B and C after A; G after A, B and C; I with R5 after A and C (R5's tests, which need an `S`, after R1); R6 after A, B and C
   (its launch suite, which reaches R1's sweep and lock, after R1); K0 after A, B, C and R6; R1 after A, B, C and R6; R7 after A, B, C
   and R6; H after A, B, C, K0 and R6; E and R8 each after both E and R8 (the SDK runner calls R8's builder for every profiled call,
   and R8's tests run git through E's runner); D with R2 after every app part but J; F after D, E and R8; R4 after D (with R2), R1
   and R6. (Check of the dispatch check's revision: as first written this rule ran A, B, C, E, G and I at once and E before R8,
   which would have reached stubs; C stands in each list because the log lines' repository hash is C's `HostGitNotices`.)

**Facts step 0 must establish first** (5.3): S0-1 (event list) for C, E, F; S0-2 (submodule children) for C, E; S0-3 (option R's
key lists) for R1, R4; S0-4 (calls before a project is recorded) for B, D, J; S0-5 (tests in `Task.detached`) for D, E; S0-6 (test
files with local remotes or hooks, and their owners) for D, E, H; S0-7 (regions re-read) for every part; S0-8 (`sandbox` never reset
to `nil`) for A; S0-9 (new test file names free) for every part with new test files. Nothing is dispatched before the freeze, and
the freeze includes these facts. Step 0 is done (5.3). **Step 0b** (this revision) had to be done before the freeze: S0-10 for
R6; S0-11 and S0-12 for C and R4; S0-13 for R6 and R8; S0-14 for R1, R6 and R8; S0-15 for R1, R6, R7, R8 and C. The owner answered
question h on 2026-11-16 (option a) and question i (option a), so after step 0b and the freeze the waves below may be dispatched.
**Step 0b is done (2026-11-16)** and this plan is revised after it; the next step is the freeze, and nothing is built.

**The freeze, step by step after step 0b** (H3-D97). (1) **Re-read every edit region of 5.3 and 5.4 at the commit from which landing 1
is dispatched** (S0-7 again), not at `8518b99e8`: step 0b found every function the plan names where it says, but `AppStore.swift`'s
lines about 18 later than at `005d82678` (`addClonedProject`'s `detectDefaultBranch` 6463, `initRepo` 6551, `runCloneIntoControl`
8390 with its adopt at 8438 and detect at 8445, the materialisation probe 7040, `repairGit` and `verify` 8585-8586,
`activateConflictArbitration` 9710, the augmenter 4465), because other workers' uncommitted edits were in the tree; those lines move
again when those edits are committed. Part J's region table and 5.6's `AppStore.swift` row are rewritten from that re-read, and each
part's dispatch names its regions by function as well as by line. `SessionController.vmShareRoots` (716) and
`WorktreeManager.commitStaged` (810) were unchanged, and H1-0's `SessionFileOpen` API was present. In the same re-read, confirm that
the start point `NvrsionTrunk.ensureTrunk` passes to `worktree add` (122-123) is an object id or a local branch, so that the call sets
no upstream and needs no replay (step 0b's S0-10 left it to dispatch). (2) Freeze section 4's
declarations, with step 0b's changes (5.3, the freeze). (3) Freeze the three key lists in the matcher's notation and the documented-key
fixture. (4) Dispatch wave 1. **Replaced by the dispatch check's steps below** (H3-D102): (2) becomes code, and (3) moves to part R6.

**Wave 0, the freeze as code, step by step after the dispatch check** (H3-D102; 5.3, "The freeze after the dispatch check").
- **When.** After the unrelated change P1 is committed. P1's uncommitted edits touch one file landing 1 also edits,
  `Tests/NucleicCoreTests/HydrangeaMaterializationMacVerticalSliceTests.swift` (part D adds both traits to its `@Suite` line), and
  `AppStore.swift` (in `SyncHostBridge`, about 33580-33700, outside every region of part J); once P1 is committed that is no conflict,
  and the plan needs no change for it. The dispatch check's read at `bc51b9825` found part J's `AppStore.swift` sites back at the
  `005d82678` numbers of 5.3 (694, 4447, 6445, 6531-6539, 7021-7022, 8372-8448 with 8403, 8420 and 8427, 8567-8568, 9692-9696): the
  "+18" step 0b saw is gone. They move again when P1 lands, which is why step (1) re-reads.
- **(1) Re-read** every edit region of 5.3 and 5.4 at the dispatch commit, as above, and correct the plan's hints: part J's table,
  5.6's `AppStore.swift` row, and every part's regions by function and line. The dispatch check already found and applied: the
  removal of the admin directory in `WorktreeManager.removeWorktree` at 1797 (not about 1802) and its forced retry at 1775 (R7);
  `LaneWorktree.pointAdmin`'s third caller, `attach` at 84 (R8); `excludeNucleicDir` at 444-469, unowned until now (R7). Confirm the
  `ensureTrunk` start point as above.
- **(2) Write the stubs**: every new declaration of section 4 into its final file as compiling code, on both sides (section 4's
  preamble; the file list is 5.3's).
- **(3) Compile both packages on the Mac** (the integration worker), with the stubs; fix until both build.
- **(4) Commit the stubs** as their own commit; **(5) dispatch wave 1.**
The freeze does not wait for the owner's drills O27 and O28 (6.3): no declaration depends on their outcome (H3-D110).

**What changes in the waves (step 0b).** No new part and no new wave. R7 gains `GitPromotionSafety.swift`, which no other part
touches, and R8 three more regions of `LaneWorktree.swift`, which it already owned; so every file keeps the division of the table below
(`WorktreeManager.swift` K0 and R7 by function; every other file one writer). `AppStore.swift` is not touched by any of step 0b's
changes and keeps exactly one writer, part J, in wave 5. A grows to 1.0 and stays alone with its compile check in wave 1 (the changed
`HostGitKeyValue` is what every runner part compiles against). R8 (wave 1) grows to 4.0 beside E's 3.25 and is still off the critical
path. R6 (wave 2) grows to 4.0; its declarations-first step now also writes `HostGitCommitPrecheck`, `commitPrecheck`,
`profileDirectory`, `removeProfile`, `sweep` and `matches`, which R1 (`readLocation`), R2 (the pre-check and the removal) and R7
consume, so they must be in before wave 3, as R6's declarations already had to be. R1 (wave 3) grows to 5.5 and stays the longest
of wave 3; R7 (wave 3) to 1.0. D's writer with R2 (wave 4) grows to 4.75 (D 3.0 + R2 1.75; printed here as "about 4.0" until the
dispatch check); R4 (wave 5) to 4.0 and stays the longest of wave 5. The critical path was A 1.0, R1 (from about day 1.75 to 7.35),
D with R2 4.75, the wave-4 check, R4 4.0; the dispatch check replaces it (below, and 5.7's calendar).

**What changes in the waves (step 0's revision).** Two new parts: R6 (app, needs only A) goes into wave 2 with B and C, declarations
first, because R1 and D consume its key lists and pure functions; R8 (SDK, needs nothing from the app) goes into wave 1 with E,
declarations first, because E's preludes call it. R3 leaves wave 3. R1 now consumes R6's declarations and grows to 4.0, so it
starts in wave 3 as soon as B's, C's and R6's declarations are in, and runs alongside C. D's wave-4 dependencies add R6's
declarations. The wave-4 compile check adds R6, R8 and the profile's environment (F compares it); the Linux pass adds R4's and R8's
equivalence suites against two built gits (5.3, integration). New `@Suite` traits: `.hostGitTestTrust` (frozen in 4.1, checked at
the wave-4 compile with `.localGitTransport`) and the three new hydrangea test-target traits (checked when E is compiled).

**What changes in the waves (the third review).** R6's declarations-first step now also writes `HostGitDescriptorFiles.swift`'s
declarations, and B's declarations add `checkCommonDirectoryChildren` and `linkFreePath`; both are still in wave 2. The new part
**R7** goes into wave 3 (it needs R6's and B's declarations, as H now does for its one prune call). R8 (wave 1) also edits the SDK's
three lane files, which no other part touches. R1 grows to 4.5 and stays the longest of wave 3; D's writer with R2 grows to about
3.5 in wave 4; R4 (3.25) stays the longest of wave 5. Step 0b gains S0-15. The wave-4 compile check adds R7 and the changed
declarations of A (`HostGitAfterCall`, `HostGitReadLocation`, `HostGitLocationIdentity`, the refusal cases), which every runner
part compiles against. `AppStore.swift` keeps exactly one writer, part J, in wave 5; J's added launch call is in
`AppStore+GitRecovery.swift`, already J's.

**What changes in the waves (the dispatch check; H3-D102, H3-D103).** Wave 0 now writes every new declaration as compiling stubs
and both packages compile on the Mac before wave 1, so the "declarations first" steps and the declaration columns below are gone:
**no part waits for another part's declarations**. The waves keep their parts and their order, which is now only the dispatch
order: at most five writers, each next part dispatched as a slot frees, whatever its wave. What still orders the work: part J
(the only `AppStore.swift` writer) waits for the check of waves 1 to 4 with their suites (rule 5); a part's suite runs when the parts
it reaches are done (rule 8). F and R4, which write tests only, no longer wait for that check. Wave 1's check of A is now part of
wave 0's compile (the frozen text meets `Project` and `SessionFileOpen.Identity` under the Swift 6 language mode there); A's suite
runs on the rolling check. Sizes: K0 2.35, R6 4.25, R7 1.25; the calendar is 5.7's.

**The waves** (after the dispatch check; the table as it stood before it follows).

| Wave | Writers (dispatch order; each as a slot frees) | Must be in the tree first | Mac check |
|---|---|---|---|
| 0 | the freeze worker alone: re-read, stubs on both sides, compile, commit (5.3; above) | P1 committed; the dispatch commit, with the regions re-read there | **Yes: both packages build with the stubs** (the integration worker), before the stubs are committed |
| 1 | A (with e7's A share; 1.25), E (3.25), R8 (4.25), P (0.25), D0 (0.1; H3-D120) | wave 0's commit | rolling (rule 8); D0's suite at once |
| 2 | B (3.0), C (with e7's C share; 4.5), R6 (4.25), G (1.5), K0 (2.35) | wave 0's commit | rolling |
| 3 | R1 (5.6), I with R5 (1.25), H (0.75), R7 (1.25) | wave 0's commit | rolling |
| 4 | D with R2 and e7's D line (4.75) | wave 0's commit | rolling; then **the check of waves 1 to 4 with their suites**, the traits on the `@Suite` lines included, before J |
| 5 | F (0.75) and R4 (4.0) as slots free after D is dispatched; J (1.75) last | F, R4: wave 0's commit. J: the check of waves 1 to 4, green | integration (5.3), then the Linux pass below |

The waves as they stood after step 0b, before the dispatch check (kept for the record):

| Wave | Writers (dispatch order) | Must be in the tree first | Compile check on the Mac before the next wave |
|---|---|---|---|
| 0 | none: step 0 (S0-1 to S0-9), step 0b (S0-10 to S0-15; done 2026-11-16) and the freeze (supervisor), which begins by re-reading every region at the dispatch commit (S0-7 again, above) | `005d82678` or later, with H1-0's `SessionFileOpen` API; the dispatch commit, with the regions re-read there | — |
| 1 | A (with e7's A share), E, R8 (declarations first), P | the freeze | **Yes, of A** (NucleicCore builds; `HostGitTypesTests` passes). Not because a signature is unfrozen: every app part compiles against this one file, and it is where the frozen text first meets `Project` and `SessionFileOpen.Identity` under the Swift 6 language mode; a mismatch found here costs one fix instead of fifteen. E and P need no check before wave 2 (nothing consumes them before wave 5) |
| 2 | B, C (with e7's C share) and R6 (declarations first) first; R6's bodies wait for B's declarations; then G and K0 as slots free and B's declarations are in (rule 6); E and R8 still writing | A, compiled | **No.** Wave 3 relies only on declarations frozen verbatim in 4.1: `HostGitTrust`, `HostGitQuarantine`, `HostGitLocationResolver` (B); `HostGitHardening`, `HostGitExecutables`, `HostGitUserProgramCache`, `HostGitNotices` (C); `HostGitProfileKeys`, `HostGitProfile`, `HostGitCommitPrecheck` (R6; step 0b adds the pre-check, the profile naming, removal and sweep, and the matcher); `HostGitStaging.withCheckedIndex` and `GitIndexFile` (K0). The integration worker compiles B, C, R6, G and K0 as each finishes and runs their suites, in parallel with wave 3 |
| 3 | R1 (declarations first), I with R5, H, R7 (third review) | the declarations of B, C and R6; K0's (for H) | **No.** Wave 4 relies on declarations frozen verbatim: everything above, `HostGitLFS` with R5's overload (I), `HostGitReadRepository` (R1). Wave 2's rolling check must be green before D's writer reports done |
| 4 | D (with R2 and e7's D line) | the declarations of A, B, C, R6, I with R5, and R1, and K0's (`GitIndexFile`, which R2's M14 gate reads) | **Yes, of waves 1 to 4, with their suites.** Wave 5 depends on what is not frozen verbatim in section 4: the exact argv and environment the two runners produce (F compares them), the read profile's outputs (R4), and the behaviour J's real-git tests run through D's runner. `LocalGitTransportTrait`, which H's and D's `@Suite` lines name, is frozen in 4.1 and is checked here too |
| 5 | J (the only `AppStore.swift` writer), F, R4 | waves 1 to 4 compiled and green on the Mac | integration (5.3), then the Linux pass below |

After step 0's revision: wave 1 four (A, E, R8, P); wave 2 at most five (B, C, R6 with E and R8 still writing, then G and K0 as E,
R8 and R6 finish); wave 3 at most five (C 3.75 and R1 4.0 are the longest, with I, H and whatever of wave 2 remains); wave 4 D (3.0)
with C or R1 if not done; wave 5 J, F, R4 (R4 2.75 is the longest). The critical path is A 0.75, R1 (from about day 1.5 to 5.5), D
3.0, the wave-4 check, R4 2.75 (5.7's calendar). As first written: wave 1 three; wave 2 at most five (B, C, G, K0, E); wave 3 at most five (C is the longest part and is usually
still writing, with R1, I, R3 and H); wave 4 one or two (D, and C if not done); wave 5 three. The critical path is A 0.75, C 3.75,
the wave-4 check, J 1.5 (5.7's calendar).

**Files that more than one part touches, and how they are divided** (every other file of landing 1 has one owner, as 5.7's final
table lists; checked across all parts, option R's, e7's and P included):

| File | Parts | Division |
|---|---|---|
| `Sources/NucleicCore/Git/WorktreeManager.swift` | K0 and R7 (third review; R3 is not built, step 0's revision) | K0: `finalize(_:commit:onCommit:)`, `finalizeForShip`, `commitStaged` (760-826). R7: `excludeNucleicDir(inRepoRoot:worktreeBase:)` (440-469; dispatch check), `removeWorktree(…)` (1628-…, including from step 0b its two `worktree remove` calls at 1764 and 1804, the forced retry at 1775 and the admin removal at 1797), `restore(_:in:)` (1932-…) and `reconcile(_:expected:)` (1970-…). No function in common; K0's functions lie between R7's first and the others, each a separate function. As first written, R3 owned the bodies of `status(of:)`, `diff(of:_:)`, `unmergedFiles(of:into:)`, `shippableFiles(of:into:)`, `blobSHAs(of:ref:paths:)` (491-620) |
| `Sources/NucleicCore/NvrsionTrunk.swift` | H only (R3 is not built) | H: `ensureTrunk` (105-…, the prune at 118; third review), `land` (145-…), `recover` (258-…), `trunkPromotionBody` (451-…), `commitSessionFiles` (632-…) and the new `trailerParagraph` directly after `commitSessionFiles` (before `promoteSession`, 676). R3: the bodies of `sessionDiffStat` (862-906) and `sessionDiff` (912-…) |
| `Sources/NucleicCore/Git/GitRunner.swift` | D, R2, e7 | one writer (D's) for all three; no division needed |
| `Sources/NucleicCore/Git/HostGitLFS.swift`, `Tests/NucleicCoreTests/HostGitLFSTests.swift` | I, R5 | one writer (I's); R5 is an `extension HostGitLFS` appended after I's enum, and tests appended after I's |
| `Sources/NucleicCore/Git/HostGitTypes.swift`, `Tests/NucleicCoreTests/HostGitTypesTests.swift` | A, e7 | one writer (A's) |
| `Sources/NucleicCore/Git/HostGitHardening.swift`, `HostGitHardeningTests.swift`, `HostGitHardeningGitBehaviourTests.swift` | C, e7 | one writer (C's) |
| `Tests/NucleicCoreTests/GitRunnerHardeningTests.swift` | D, R2, e7 | one writer (D's) |
| `Tests/NucleicCoreTests/NvrsionPromotionSafetyTests.swift` | H only | D does not touch it even if S0-6 lists it; H would add a trait to its `@Suite` line then (S0-6 does not list it for one, so H adds none; a trait named in wave 3 is safe, D0 fills both in wave 1, H3-D120) |
| `Tests/NucleicCoreTests/Support.swift` | wave 0, then D0 only (H3-D120) | wave 0's stubs of the two traits, then D0 fills their bodies; D only names the traits on other files' `@Suite` lines |
| the existing test files S0-6 lists | D (app), E (hydrangea) | every `@Suite` attribute line of the file and nothing else (H3-D112), plus T2, T5 and T6's named tests and E's one edit in `HydrangeaLaneTestMesh.swift` (5.3); a listed file that another part owns (for example `GitDirResolverTests.swift`, G's rewrite) gets the trait from its owner; a file on both T1's and T4's lists (`HydrangeaMaterializationMacVerticalSliceTests.swift`) gets both traits from D in one edit |
| `hydrangea/Sources/HydrangeaCore/Support/HostGitHardening.swift`, SDK `GitRunner.swift` | E, R8 | one writer (E's) for both files; R8 writes only its own new file, and E's preludes call R8's frozen declarations |

As first written, two writers owned regions of the same file in `WorktreeManager.swift` (K0 and R3) and `NvrsionTrunk.swift` (H and
R3). With R3 not built (step 0's revision), each of those files had one writer again. **After the third review**
`WorktreeManager.swift` has two writers again, K0 and R7, divided by function as the table says; `NvrsionTrunk.swift` keeps one
writer (H, whose region gains `ensureTrunk`'s prune); `ProjectRelocator.swift` and the three SDK lane files have one writer each
(R7, R8); `AppStore.swift` keeps its one writer, part J, in wave 5.

**Edit sites as re-read at `005d82678`** (S0-7 repeats this at dispatch; step 0b's re-read at `8518b99e8`, in a tree with other
workers' uncommitted `AppStore.swift` edits, found the `AppStore.swift` sites about 18 lines later, as the freeze's first step says). Three commits landed after the plan was written
(`0dbe9eb6d`, `d8425c3b9`, `005d82678`); of the files landing 1 edits, they changed only `AppStore.swift` and `SessionController.swift`.

| Part | Site | Was | Now |
|---|---|---|---|
| J | `projects` `didSet` | 694-699 | 694-699 (unchanged) |
| J | `addClonedProject`'s `detectDefaultBranch` | 6415 | 6445 |
| J | the `initRepo` call | 6501-6509, named `addProject` | 6531-6539, in `createProject(name:parentDir:nucleicControl:initGitRepo:)` (6480); `addProject(name:rootPath:defaultBranch:)` (6364) runs no git |
| J | `runCloneIntoControl` | 8342-8420; clone 8373, `adoptUpstreamRemote` 8390, `detectDefaultBranch` 8397 | 8372-8448; 8403, 8420, 8427 |
| J | `activateConflictArbitration()` | 9662-9666 | 9692-9696 |
| G | `SessionController.vmShareRoots` | 713-720 | 713-720 (unchanged; the property is 716-720 under its comment) |
| K0 | `commitStaged` | 809-827 | 810-826 |
| H | `aFailedCommitLeavesTheRootAndBaseExactlyAsTheyWere` | 395-408 | 394-408 (the `@Test` line is 394; the file is unchanged) |
| (cited) | the turn-end refresh; `NvrsionTrunk.sessionDiff`'s caller; the fourth push site | `AppStore.swift` 20174-20180, 18197, 33866 | 20240-20246, 18228, 33932 |
| (cited) | the lane bundle fetch | `HydrangeaNodeLanes.swift:9603` | 9611 |

Every other region of 5.3 and 5.4 (the app and SDK runners, `NucleicPlatformTools.swift`, `AppStore+HydrangeaGate.swift`,
`AppStore+GitRecovery.swift`, `WorktreeManager.swift`, `NvrsionTrunk.swift`, `ProjectConvergenceFollower.swift`, `Support.swift`)
was re-read at `005d82678` and is where 5.3 says.

**Edit sites as re-read at `e3a1888e4`** (wave 0's first step, S0-7 at the dispatch commit; the full tables are in
`.orchestra-notes/h3-wave0a.md`). Since `bc51b9825` the tree gained P1 (`18e89e855`, `e3a1888e4`) and two merges from `dev`; of
the files landing 1 edits, only `AppStore.swift` (P1's hunks at 33577-33705, in `SyncHostBridge`) and
`HydrangeaMaterializationMacVerticalSliceTests.swift` (hunks at 960-985 and 1276-1336; its `@Suite` attribute at 16-18 untouched)
changed, and none of the merges' eight files is edited by any part. Every function, type and region of 5.3 and 5.4 is where it
says, under the same name; part J's sites are at the numbers of 5.3, and 5.6's `AppStore.swift` row stands. Hints refined, none
moved: G's mount block is 2570-2582 (with its comment; the `GitDirResolver` call at 2580) and `ensureRunning(spec)` is at 2611; the
SDK's `pointAtExecutable` ends at 126; `finalize` ends at 779 (781 is `finalizeForShip`'s `@discardableResult`). The start point
`ensureTrunk` passes to `worktree add` (122-123) is a local branch name: `trunkBranch` when `rev-parse --verify` finds it, else
`-b trunkBranch base` with `base` = `project.defaultBranch.value` from both callers (`AppStore.swift` 15059-15061 and `recover`
via 12222-12224), a name `ProjectCloner.detectDefaultBranch` records from `rev-parse --abbrev-ref HEAD` (or `main`).

**Review angles after integration** (one reviewer per concern; each reads the parts named and the drills that exercise them):
1. **The pins and the spawn environment** (C, D, E, F, e7): the argv order of 3.6.1, the locked keys, the deny list, `gh`'s
   `GIT_CONFIG_COUNT` form, the version rule and the Apple shim, the PATH filter, `maxPrefixCount`, and that the e7 flag omits exactly
   c1, c2, d1, d2 and the snapshot's ssh command and nothing else.
2. **The pointer and link rules and the trust records** (A, B, J's publish and pending scopes): the link-free walk, steps 4 to 7, the
   bounded resolution in the snapshot, the exempt set, the pending scope's reach, the after-call check, quarantine.
3. **The scratch mounts** (G): selection, the nested-root refusal, the check at mount time, the deleted `GitDirResolver` functions.
4. **The checked index copy** (K0, H): the index parser against `gitformat-index` at v2.56.0, the lock and write-back (from the
   dispatch check through a descriptor of `GIT_DIR`, H3-D113), the identity comparison between `add` and `commit`, the copy's
   directory.
5. **The app-owned git directory** (R1, R2, R4 to R6, R8; this revision): what `S` holds and links, the carried and never-carried
   lists against git's documentation, the required markers, the refusal in place of the fallback, the config replay and the pointer
   fix-up against plain git's results, the inert-query list, the SDK's root rule; and, as first written, the read scopes' reach,
   the LFS push against `S`. From the third review also (R6, R7, R8, B): every descriptor write (`openat`, `renameat`, `unlinkat`
   with `O_NOFOLLOW`, the identities compared), step 5a, the replay's lock and install, the escaping and read-back of `S/config`, the
   app's and SDK's prune and repair against git's own results, and the verbs refused in the profile. From step 0b also (R1, R2, R6,
   R7, R8): one `S` per git directory and its creation, refresh, sweep and removal; the include of a worktree's own keys; valueless
   entries end to end; `core.bare` for a bare location; the matcher and the three lists against git's documentation and S0-14's
   classification; the `commit` pre-check and `--allow-empty`; `worktree remove` only with `--force` after the probe; and the four
   by-path sites now written by descriptor (`GitPromotionSafety.removeWorkspace`, `LaneWorktree`'s `dropStaleEntries`, `unlink` and
   `pointAdmin`). From the dispatch check also: `excludeNucleicDir` (R7), the `locked` functions (R8), the listed admin-directory
   name and the split `profileDirectory` (R1, R2, R6, R8), `HostGitRepositoryLock`, the launch recovery and the launch sweep (R1, R6,
   J's call), and the documented-key fixture against git's own listing (R6).
6. **Honest use** (D, I, J, R5, e7, P, run with real tools): Git LFS from a Finder launch; Managed Git in token mode and in key mode
   with signing; "Convert to control"; a new Control project and a Control clone of a `master` repository; a never-sandboxed project
   with a repository-local ssh key, credential helper and signing key, which keeps them; the label of the pre-land hook. Drills O6,
   O7, O9, O10 and the e7 check of O7 are its script.

**The Linux pass** (a scratch container, after the Mac integration): compile `NucleicCore` and its test target, and the hydrangea
package; run the suites of A, B, C (pure and real-git behaviour), E, F, K0 (`GitIndexFileTests`, `HostGitStagingTests`), R1, R4,
D's `GitRunnerHardeningTests` and I's `HostGitLFSTests`, with the system git of the container. The `#if os(macOS)` branch of
`HostGitExecutables` (the Apple shim) is compiled out there; the builder confirms that the other branch compiles and that every
POSIX call has its `#if !os(Windows)` guard. The configured-hook test runs if the container's git is 2.55 or later and records a skip
otherwise. Windows is read, not compiled (5.3). From step 0's revision the pass also runs R6's and R8's suites, and runs R4's and
R8's equivalence suites and C's `inertQueriesRunNothingWithHostileConfig` a second and third time with git 2.39.5 and the newest
release built from source in the container (about 15 minutes of build each, as this revision did), so the pointer fix-up (needed
before 2.48) and the decoy (2.55 and later) are exercised by real git. From the third review it also runs R7's suite, and the
comparison matrix of R4 includes the partial clone (over a local `http` listener in the container, run with the container's system
git, because the gits built from source have no http transport), the markers on reads and `relativeWorktrees` (git 2.48 and later
only; recorded as skipped on 2.39.5). From step 0b the gits built from source are built with libcurl and expat, as step 0b built
them, so the partial-clone kinds run on 2.39.5 and the newest release too; and R4's per-worktree, valueless and bare tests and R2's
pathspec-commit test run on all three gits.

### 5.10 As built: rounds 6a to 6k (as-built pass of 2026-11-26)

What each fix round after the freeze did, as its integration report gives it. The "round" names are the supervisor's: 6a to 6c are the three edit-only fix rounds before integration 4a, 6d and 6e are
integrated together (integration 5a), and from 6f on each round has its integration (6f: integration 6a, 6g: 6b, 6h: 6c, 6i: 6d, 6j: 6e, 6k: 6f). **Rounds 6a to 6h were merged into `dev` on 2026-11-24. Rounds 6i, 6j and 6k are
written, compiled, tested and reviewed on the branch `nucleic/humble-river-wren-of38`; they are NOT committed and NOT merged. The second as-built pass added three summaries below (round 6l; the 6l correction with the app side of package round 10; package round 10), which are on the same branch and equally NOT committed and NOT merged; the final proof pass and the whole-suite run were not part of that second pass; they are recorded since, in the block at the end of section 9, "FINAL PASS OF LANDING 1 (2026-11-26): FIGURES FILLED" (the code is still NOT committed and NOT merged).** Decisions are in section 9 (H3-D124 to H3-D243) and texts in 3.10; stated limits in section 10. Counts are the reports' own.

- **Round 6a (the hardening file: review 1's findings).** The runner's `prepare` refuses any caller option that undoes an inserted flag or overrides a pin (git's prefix matching; a table); the bundle source must be an absolute regular
  non-link file outside every root; `checkout` and `switch` get `--quiet`; `gh` starts in the app's empty folder with `GIT_WORK_TREE` set; pin order is variable pins, caller options, fixed pins last; caller global options other than `-c`,
  `-C`, `--git-dir`, `--work-tree` are refused; `fetch` gets `--no-write-fetch-head`; sequencer actions are refused by prefix. Verified on the Mac (git 2.54.0): `HostGitHardeningTests` 46/46, real-git suite 45/45, and five failures that
  were the same on the pre-round sources.
- **Round 6b (call sites).** Operands: a private `operand` helper refuses an empty or dash-leading operand; `--end-of-options` at every site that accepts it (git 2.24 or later); the upstream's remote and branch go through
  `validateName`; `NvrsionTrunk.recover` stages with `:(exclude,literal)` per submodule entry; **all six merge sites run inside the checked-index wrapper and the runner's merge gate requires the app-owned copy**. Thirteen tests fail on the
  pre-fix sources, among them the race itself. Honest loss: a repository whose index holds a submodule entry merges only by fast-forward.
- **Round 6c (fix and repair rounds 6c-1, 6c-2; J follow-ups).** Product fixes G1, G3, G10, G7, G6, G11, E20 (reftable), E25; test repairs (four nvrsion tests, G4, G8, G9, E12); Control projects stored with a disabled sandbox. Integration 4a: the
  three edit-only rounds compiled as written (8 builds, exit 0); product changes P1 to P5 (among them a baseEnvironment pin for a bare location, the commit lock taking the replaced file's mode, and a batched `ls-tree` for the trunk's observed
  paths: an oversized landing from 67.4 s to 5.5 s); 81 suite runs in one pass, 80 green (the open item: an intermittent CRLF "modified" test, O1). Integration 4b: the whole app suite, **5,715 tests in 527 suites and XCTest 136 with 0
  failures; 4 failing tests, none of this landing** (a spike-results file not committed, the CRLF item twice, a load-sensitive VM-environment test).
- **Rounds 6d and 6e (wave 0 of types, byte-exact path helpers and every text; then runner, resolver, call sites, the app store, the recovery UI; then the second round after four reviews: runner gates, descriptor working directories, key lists).** The
  supervisor's six decisions of round 6d are in "Rulings and decisions without an H3-D number". Integration 5a (6d and 6e together): **9 compile fixes**, a confirming pass of **114 suite runs, all passing**, **13 proofs that all bite**;
  product fixes: the user-program cache always watches `<C>/config` and `<G>/config.worktree`; the deadlock fix (`GitRunner.inertProbe(trust:)`, ten production callers); a DEBUG re-entry precondition; the owners' union cached until the next
  write (21.5, 58.6, 180.7 and 349.1 ms at 1, 25, 100 and 200 owners; it was 21.6, 121.6, 1125.7 and 4217.2).
- **Round 6f (H3-D124 to H3-D141; 80 findings, 51 fixed; eight writers, 63 files).** Staged clones and inits, the lock deadline, the Codex rollout rule, the recovery list's way out, `GIT_NO_REPLACE_OBJECTS`, `--no-deref` ref writes, signing
  pins, the first-URL rule's first form, texts M36 to M44. Integration 6a: **compiled at the first build with 0 compile fixes**; **landing suites 127 of 127 runs, 1,279 tests; the host-git group 815 tests in 89 suites**; **73 one-edit reverts
  in 14 grouped builds, all 73 bite** (one only after its test was strengthened); product corrections P1 and P2 (`home` is the guarded child's HOME) and P3 (default signal dispositions and an empty mask for every child, H3-D138); facts
  measured on APFS (the `RENAME_EXCL` table of H3-D124).
- **Round 6g (H3-D142 to H3-D150; 59 files).** Reserved destination names, the signing pin as an exact address, no include look, the move rewritten around the recorded worktrees, the after-call HEAD check, and the texts M43 to M49. Integration 6b:
  **1 compile fix (a test)**; the round's suites green after 3 test corrections; **proofs 60 of 60 bite** (57 in their group, 3 only alone); **landing 137 of 137 runs, 1,353 tests, on the frozen package round 6 and on round 7**; product
  corrections P1 (the launch sweep captures the data root before detaching and never creates the staging folder) and P2 (a thread name); facts M1 to M14 on Apple git 2.54.0, all as planned except M4 (`onbranch:` opens the repository's FIFO
  include: the bounded residual of H3-D133) and M3 (only `~/.gitconfig` is read when both global files exist).
- **Round 6h (H3-D159 to H3-D172; 60 files, with package round 9).** No text names a command for the user; the placeholder at mode 0500; the descriptor removal walk without a depth limit; End Rebase; the recovery list refreshed after every
  integration; the trust root index and owners' cache; capture limits for every spawn path; texts M45 to M55. Integration 6c: **no compile fix**; **the whole app suite in one process: 6,301 tests in 628 suites, one failure (the known older
  `ClaudeStepBoundaryTests.stepResumeIsRefusedWhenOffAndFailsTypedWhenOn`), XCTest 136 with 0**; the landing list 148 of 149 runs (1,492 tests); one approved product correction (P-a, the store's inside-a-root check in both path spellings) and
  ten test corrections with every expectation kept; one hardened status about 23 ms and 697 folds with 1 owner and with 200. **Its proof table was NOT run then** (163 rows prepared; `wb-settle` and `i8-pa` run and both bite; the other 161
  moved into integration 6d). Package round 9 (integration 7): compiled at the first build, one class-P fix, **the whole package 6,939 tests in 698 suites, XCTest 43 with 0 failures**; Linux with glibc sound.
- **Round 6i (H3-D173 to H3-D187 and part K; nine writers, 71 files, +10,755 and −758).** The carried patch walked from a held descriptor, the firmlink fold, capture limits that drain writes instead of killing them, the staged convert, End Rebase
  narrowed to recorded chat worktrees, `GitError` without its argv, part K (the app's own file operations in agent-writable folders: `copy_artifact`, Build/Run, the Terminal panel, MCP reads, attachments, the vault), the agent-route
  texts M67 to M95. Written 2026-11-24 to 2026-11-25. Integration 6d: **1 compile fix (a test)**; the confirming pass of **140 runs**; every run passed except five deferred tests (class P, fixed in 6j); `h3-6i-suites` = `276103b84e`.
  **The first run of the revert-proof table (`h3-int-6d-proofs1.md`): 98 rows of 6i: 88 bite, 5 do not bite (`k-root` as written, `k-mcp`, `k-mcp-actor`, `k-detect`, `k-limit`), 4 are not provable at that state because their tests failed
  anyway (`i-bundle`, `i-looseref`, `i-looseref-walk`, `i-clonecatch`; re-run after 6j and 6k) and 1 is a drill (`k-term`); the confirmations of X6i-3 and X6i-4 (7 reverts) show that no test failed under them (6j added tests). Round 6h's 161 rows
  (`h3-int-6d-proofs2.md`): 160 bite, 1 does not (`w5-main`), none superseded, none uncovered; 124 stored diffs applied, 37 were re-made.** **The first Linux build of the app's daemon on this landing (`h3-int-6d-linux.md`): `nucleicd` builds and
  links on Linux with glibc with 0 source fixes (565 s; the static musl build was already broken on `dev`); the probe target of the two pure suites ran 5 of 5 and 11 of 13** (the two failures were also failures on the Mac).
- **Round 6j (H3-D188 to H3-D213; six writers, 60 files, +6,584 and −561).** Route keys for refusals raised before a repository is known, the HIGH of the carried patch's prefix fold, the input hold, End Rebase in the session's own folder, the
  pre-land hook's time limit, `copy_artifact` by `fclonefileat`, the Build/Run confirmation, the firmlink aliases and the nine Greek folds, the symbolic-ref probe. Written 2026-11-25. Integration 6e: **3 one-line compile fixes** (a tuple label in `HostGitTypes.swift`, an import and a `Comment` conversion in tests); pass 2 of **135 runs, 130 green** (the five red: the deferred hook test `aSilentSlowHookTimesOut` four times and the known intermittent materialization test once); **the five formerly failing tests all pass**; 8 class-T fixes
  and the P-log correction (no git command line in public logs, H3-D226); `h3-6j-suites` = `6af431da0b`. Closure audit: 95 rows, none NOT DONE, one PARTLY, **179 proof rows prepared** (81 new, 16 corrected, 79 re-run, 3 unchanged); four rows of 6i that no
  writer had flagged would not bite as written. Delta reviews RJ-1 to RJ-5 found no CRITICAL; they raised the HIGH of the fold (RJ3-1) and the hook race (RJ2-1), which 6k took.
- **Round 6k (H3-D214 to H3-D226; three writers, 39 files of which 5 are base drift from `dev`; +2,716 and −199 including the drift).** The full case fold, the firmlink twin of the host-run hashes, M96, the hook race without a task group, flagged sources
  not cloned, the size-bound table extended, M37', a locked move's copy unlocked before removal, the hold released at every `start`, names starting with `-` not offered. Written 2026-11-26. Integration 6f: **compiled at the first build with 0 compile fixes
  (580 s)**; pass 2 of **133 runs, 132 green** (only the known intermittent test red; 5 of 5 alone); 3 class-T fixes (two runner-site tests that could never reach their sites, one prefix pin) and the M37' modifier order; the six new suites 4 times each: all
  24 runs green; the hook tests pass in 1.8 to 3.9 s with the watchdog not fired; **the Linux build and probe (`h3-int-6f-linux.md`): `nucleicd` builds with 0 source changes (583 s); the 12 pure suites compile unchanged and all pass but one test bug (a
  duplicated file name when two errno values are equal on Linux; fixed in 6l)**; `h3-6k-suites` = `a6b783ccc3` (39 files, +2,727 and −200 against `h3-6j-suites`). Closure audit: 80 rows, none NOT DONE; **the complete proof table for the final pass is 376 rows
  (6k 34, 6j 81, 6i 98, 6h 163): 345 to run, 27 stand, 3 dropped, 1 drill**, in two halves of 47 and 45 builds. Delta reviews RK-1 to RK-3 found no CRITICAL or HIGH finding as written; facts F4 then measured two Unicode-16 pairs the fold does not
  close (H3-D214).
- **Round 6l (H3-D227, H3-D240 to H3-D242; three writers WA, WB and WC, 16 files, six of Sources and ten of Tests of which three are new, +1,407 and −100; written 2026-11-26).** The rebase-state bounds of the other worktrees, of the main worktree and of the call's own, and the pre-land hook ended by process group (WA); the fold keeps the dotless ı apart and decomposes the two kernel-only letters (WB);
  the carried patch's link rule `nonascii-link` with its DEBUG seam, the locked-clone proof and the backstop that clears only the lock bits, the cancellation wording, and the Linux errno test fix (WC). **Integration 6g: compiled at the first build with no compile fix (309 s, incremental); pass 1 of 118 runs, 117 green; pass 2 of 127 runs, 126 green: in both the one red run is the known older intermittent test** (`AppStoreProjectMaterializationTests`, "a transiently refused start is re-attempted by the node and lands": red in the suite run twice, green alone 5 of 5 on that occasion;
  section 10, item 109); no class-T or class-P repair; the three new suites five times each, all 15 runs green; `h3-6l-suites` = `c1232e1a6d`. **Review RL: five findings** (RL-1 HIGH if measured, then refuted; RL-2 and RL-3 LOW; RL-4 and RL-5 nits) and the closure of eleven findings of round 6k, some of them partly or without proof (section 9). **Facts measured:** facts F5 (on Apple git 2.54.0 a block with only the `index <a>..<b> 120000` line never creates a link, in any variant tried; a rename or a copy of an
  existing link makes a link with no mode and no index line, which only the walk of the listed paths catches). **Proof rows:** 22 rows of 6l in the final table (19 to run, 3 pins); the figures: run in the final pass, see the block at the end of section 9 (every 6l row that was run bites, including `l-fold-decomp` and `l-hook-group` on the Mac; none of the four rows that do not bite is a 6l row; the 3 pins have no revert and pass in the suites). **Not verified at the time of the second pass (now recorded in that block):** the final pass and the whole-suite run.
- **The 6l correction and the app side of package round 10 (three writers: 6l-fix, WAPP, and the RM writer; written 2026-11-26).** The scan's third pattern (the `index … 120000` line) as hardening, with a pin of git's behaviour; `moveFailedText` and the one changed text (M98); the two musl import blocks; the parity suite `HostGitPackageParityRoundTenTests` (rows P1 to P5); five test and doc hardenings from the review (RM-1, RM-2, RM-3, RM-4, RM-6). **Integration 6h: compiled with package round 10 at the first build (373 s, no error);
  pass 1 of 187 runs, 186 green; pass 2 of 196 runs, 195 green (the known intermittent test again; here it also failed once alone in five runs); the new suites five times (the parity suite six); `h3-6l2-suites` = `438c61f5da`.** The review of the correction: clean, seven LOW findings (RM-1 to RM-7). **The freeze:** `h3-final-source` = `6abe5ca6e3` (app and package together: 121 files against `HEAD`, 25,542 insertions and 1,088 deletions; Sources 43, Tests 56, `hydrangea/Sources` 13, `hydrangea/Tests` 8,
  `hydrangea/Plugins` 1); its build took 124 s and 15 of 15 runs of the parity suite, the 6l files and the other touched suites passed; the one parity difference it showed is in item 108. **Proof rows:** 4 of the correction (3 to run, one pin) and 15 parity rows (the parity suite's reverts, app and package halves) in the final table: run in the final pass, see the block at the end of section 9.
  **The final Linux pass** (the app's own build on Linux and the static musl builds): the daemon `nucleicd` builds on glibc; the four static musl builds (aarch64 and x86_64, debug and release) link statically; the probe `MuslRuleProbe` passes and its revert bites; the app's pure suites (33 filtered runs of a probe target, git 2.47.3) all pass except the pre-land hook suite, which showed **the Linux-only hook difference** (H3-D242; item 82).
- **Package round 10 (H3-D228 to H3-D239 and H3-D243; a planner, six writers, three fix writers and a last fix, WAPP above; 22 files in the integration's hand-over, 16 modified and 6 new test files; between `h3-sdk-r9-verified` and `h3-sdk-r10-verified` 14 files of `hydrangea/Sources` and `hydrangea/Plugins` changed, +987 and −101; written 2026-11-26).** The runner drains a flooding write to its end; the state files git reads whole are bounded in the main git directory and the admin folders; more `worktree add`, staging and bundle forms are classified as the app does;
  `GIT_ADVICE` and trace2 are locked; the replica's undo and reset claim only what the disk holds; the parked-edit Discard goes through the descriptor gate; the fold gets the two kernel-only decompositions; per-site capture limits; the static musl build; the follower's marker guard. **Reviews:** four reviewers (RR-1 to RR-4), **26 findings** (8 closed with proof, 2 by compiling, 3 by reading, 1 partly, 10 stated limits, 2 open and never measured), RR-1 and RR-3 "not ready" before the fix step. **Integration:** the Linux glibc worker found three compile errors in one new test file (C1 to C3), one class-T
  repair (T1), made one test bite (T2) and applied the approved expectation flip Q-A6; the first Mac worker built cold in 531 s with no error and ran 33 filters, all passing; the second ran the proof table and then **the whole package: 6,992 Swift Testing tests in 705 suites with two known environmental issues, XCTest 43 with 0 failures** (round 9's whole-package run had 6,939 tests in 698 suites, so round 10 added 53 tests and 7 suites). **Facts measured** (on Linux git 2.39.5, 2.47.3, 2.56.1 and Apple git 2.54.0): a planted `packed-refs` line makes `for-each-ref` exit 128 after printing the marker's line (the hole of RR4-1);
  `for-each-ref` never inflates the object it lists; a loose ref of 2 GiB is read whole; `status` reads `REVERT_HEAD` and `CHERRY_PICK_HEAD` whole and not the other three; `worktree add` with a dash second operand renames the current branch on Apple git; `ls-remote -b` is a usage error on git 2.39.5. **Proof rows: 69 reverts on the Mac, 68 bite, one declared pin (`r10fa-2e`); 20 on Linux, all bite; four lines are not runs.** **Closure audit:** 50 plan rows (25 closed with proof, 1 by compiling, 14 by reading, 3 partly, 4 stated limits, 3 later), 26 findings, the unreviewed delta clean, eight lines for the owner.
  **Gates:** convergence 553 pass, 0 drift, ABI 545 of 545; purity 735 files, 186 hits, 8 unclassified (the baseline's own); fixture digest and both `Package` files unchanged. **Refs:** `h3-sdk-r9-verified` `73cfefe9dc`, `h3-sdk-r10-written` `06e99b56f2`, `h3-sdk-r10-fixed` `dfbf08c5cf`, `h3-sdk-r10-fixed2` `0723572ab1`, `h3-sdk-r10-linux` `b8b6a28e18`, `h3-sdk-r10-mac1` `1ca730e552`, `h3-sdk-r10-verified` `8f03c0bd5d`; package aggregate `95c8c080e3ee4232e197dc701c4e9be0ff11c06fa2d95a5beeb51dc0a0c3179d`. **Not verified:** the whole package on Linux, the reverts on more than one git per platform, anything on Windows, and the 256 MiB sites (items 89 and 112).
- **Verified and not verified on the state of round 6k (first pass; the state of the later rounds is in the three bullets above, and the final pass, which has since run, is recorded in the block at the end of section 9).** Verified: the suites listed above on the Mac; the six new 6k suites repeated; the compile and the pure suites on Linux. **Not verified: the final proof-table run over all 376 rows, the whole app suite
  on rounds 6i to 6k, the five-times repeat of the new suites on a final state, and the owner's drills of rounds 6i to 6k (D-T1, D-T2, D-ER, D-CARRY, D-CONV, D-COPY, D-EDIT, D-BR, D-HOOK, D-SP1, D-MF8, D-DS, and part K's D1 to D5).**

## 6. Tests and the owner's drills

### 6.1 What the unit and behaviour tests prove

Without a container runtime: the exact argv and environment every class of call gets, in both runners, and that the two copies
differ only as declared; that each pinned key, flag and environment value stops its marker program under real git of the test
machine's version while git still succeeds; the credential helper order and the survival of Managed Git's token helper; the
location rule's refusals and its detection of a change after the call; the scratch mount selection, its refusals and the check at
mount time; the trailer move; the LFS step's argv and its refusal when git-lfs is missing; option R's outputs equal the normal
profile's on honest fixtures and run no repository program; from step 0's revision, that every profiled verb in both runners runs
no repository program with a hostile repository (decoy keys included where the git is 2.55 or later), that the profile's objects,
refs, reflogs, index entries, work trees and admin directories equal plain git's across the repository kinds of 3.12.5, that config
writes are replayed and pointers fixed up, that the inert queries run nothing, and that the pass-through executables and shims get
nothing; from the third review, that the branch guards match plain git with `S/HEAD` linked, that no write the app makes into a git
directory follows a link (prune, repair, fix-up, replay), that a linked child of `C` is refused, that `S/config` cannot be injected
and reads back exactly, that the required markers reach staging verbs and never reads, that an outside excludes file is copied or
refuses staging, that inert queries never fetch, and that a partial clone's write either matches plain git or is refused before it
starts; from step 0b, that each git directory's `S` carries only its own worktree's keys (a sparse linked worktree's merge stays
inside its cone), that a valueless key stays `true`, that a bare location stays bare, that no app commit with nothing to commit starts
a submodule child (nvrsion's pathspec form included), that `worktree remove` runs only with `--force`, and that every documented key is
classified by the matcher; landing 2's parser on every construct git accepts, the closed list, and that a refused setting's program never runs (only
under alternative b or c of question h).

### 6.2 What they cannot prove

Apple's git 2.39 behaving like Debian's 2.39.5 for every pin (drills O1 to O4 on `/usr/bin/git`); configured hooks being switched
off on a real git of 2.55 or later, unless the test machine has one (drill O3); Windows (no Windows leg; `core.unsetEnvVars` and the
hooks directory there are unverified); a real Managed Git token push (drill O6); virtiofs moving the host's status-change time on a
guest rewrite (drill O11); git-lfs versions other than 3.3 and their handling of `.lfsconfig` (drill O10); the cost of option R, of
part K0 and of `core.fsmonitor=false` on a large repository (drill O12); how Apple's shim selects its git (drill O1); the submodule
behaviours this revision probed on 2.47.3 only, on Apple's 2.39 (drill O4); the race itself (drill O11 can show a win; it cannot show
its absence). From step 0: which git version Apple ships for macOS 27 (drill O0); the profile on Apple's git and on Homebrew's for
the turn end, a write and a new chat (drills O2b, O3b, O4b); Windows still has no leg, and the bundled MinGit of the Windows port
plan is not in the tree. From the third review: descriptor writes on APFS through virtiofs as the agent sees them (drill O23); a
real partial clone against a hosting service with the user's global network settings (drill O25); git-lfs's handling of a `file://`
endpoint (not probed by either critic; drill O10 extended). From step 0b, five behaviours of Apple's git that step 0b measured on
Linux builds only: a valueless key (drill O27), nvrsion's pathspec commit with and without `--allow-empty` (O28), whether Apple's git
honours `GIT_NO_LAZY_FETCH` (O29), whether `worktree remove`'s child reads `S/config` (O30), and a merge in a sparse linked worktree
through another worktree's `S` (O31).

### 6.3 The owner's drills (a Mac with control chats and the container service)

Marker program: a script that appends its name to `/tmp/h3-markers.log`. "No marker" means that file did not grow. Run each drill
first with the app as it is launched normally (from Finder its runner finds Apple's `/usr/bin/git`, 2.39), then, where marked
**(brew)**, with a Homebrew git first on the app's `PATH` (launch the app from a shell whose `PATH` starts with `/opt/homebrew/bin`;
Homebrew's current git is newer than 2.54).

**Step 0's nine Mac drills, folded in** (step 0 could not run Apple's git; each is one step with its expected observation, and each
names the drill it extends):
- **O0, which git (new; step 0's drills 1 and 6).** On the Finder launch: `/usr/bin/git --version`, `xcrun --find git`, and the
  target of `/var/db/xcode_select_link`; then `sudo xcode-select -s` to the other developer directory if both exist and record all
  three again. Expect the path to follow the link (O1's S1 check). Record the version: it decides alternative b of question h (3.4; not chosen, owner, 2026-11-16).
  In a scratch repository add `hook.x.event=pre-commit` and `hook.x.command` naming the marker and run
  `git -c core.hooksPath=/dev/null commit --allow-empty -m t`: no marker if Apple's git is older than 2.54; a marker otherwise.
- **O2b, the turn-end diff (step 0's drill 2; extends O2, brew).** In a Control session's repository set `hook.pic.event=post-index-change`,
  `hook.pic.command` to the marker and the decoy `hook.post-index-change.command=x`; touch a tracked file without changing it; end a
  turn. Expect today (and with landing 1 as first decided): the marker runs; with the profile: no marker, counts correct.
- **O3b, the decoy (step 0's drill 3; extends O3, brew, git 2.55 or later).** Add `hook.pre-commit.command=x` next to O3's
  `hook.h3drill.*`; ship; let an nvrsion edit land; start a new chat. Expect with landing 1 as first decided: the marker runs; with the
  profile: no marker and every action succeeds.
- **O4b, the profile on Apple's git (step 0's drill 4; extends O4).** In a real session worktree, run the six turn-end commands with
  the profile's environment and with the plain one, and `diff` the outputs: byte-identical. Then let one nvrsion edit land and start
  one chat with the landing-1 build: the commit and the new worktree's `.git` file are as plain git would write them (`gitdir:` naming
  `<C>/worktrees/<name>`, the pointer fix-up's work on a git before 2.48).
- O20 (step 0's drill 5), O11 (drill 7), O12 (drill 8) and O4's submodule part (drill 9) are below as written; O12 adds, from step 0's
  drill 8, ten turn-end batches with a user-set `core.fsmonitor=true` (the built-in daemon) with and without `-c core.fsmonitor=false`
  on the largest repository.

**Landing 1**
- **O1, fsmonitor (brew).** In a Control session's repository set `core.fsmonitor` to the marker. Let the agent finish a turn that
  edits a file. Expect: no marker; the sidebar change count is right; LOG1 once per git in the log. On the Finder launch, record
  `xcrun --find git` and LOG1's path; run `sudo xcode-select -s` to the other developer directory if both Xcode and the Command
  Line Tools are installed, end another turn, and expect a new LOG1 with the other path (S1).
- **O2, hooks (brew).** Executable `pre-commit`, `post-checkout`, `post-index-change`, `reference-transaction` and `pre-push`
  markers in `.git/hooks`. Start a new chat, ship, push, open a PR. Expect: no marker; all succeed.
- **O3, hooks defined in config (brew; only with a git of 2.54 or later).** Set `hook.h3drill.event=pre-commit` and
  `hook.h3drill.command` to the marker in the repository config; ship. Expect no marker and a successful ship, on 2.54.x as on later
  versions (the profile; as first written, 2.54.x refused the ship with M7, which is withdrawn).
- **O4, diff programs.** Set `diff.external` and a textconv for `*.txt` to markers; open the diff on a paired phone and the
  diagnostic report on the Mac. Expect: no marker; the diff shows. Then, in a repository with a submodule whose checked-out commit
  the agent moved, set `diff.submodule=diff` in the superproject and a `diff.<d>.command` marker with a matching attribute in the
  submodule; open the phone diff. Expect: no marker, and the gitlink line shows (pin a15). With `status.submoduleSummary=true`, let an
  nvrsion edit land with no net change: no marker from a submodule clean filter (pins a16, a17).
- **O5, trailer.** nvrsion project: `trailer.h3.key=Nucleic-Session` and `trailer.h3.cmd` set to the marker; let the agent edit.
  Expect: no marker; `git log -1` in your terminal shows the `Nucleic-Session:` and `Co-authored-by:` trailers. In the project's
  settings, the caption under "Pre-land check" says that the command runs on this Mac at every edit (part P).
- **O6, Managed Git.** (a) Token mode: clone a private repository through "Add project" and ship and push a change. Expect both to
  succeed, which proves the token helper survives the reset. (b) Key mode with signing: a ship commit is signed by the managed
  key (`git log --show-signature` in your terminal) and the push uses the managed key.
- **O7, your own credentials.** Without Managed Git, with osxkeychain (system config) and a global `core.sshCommand`: push over
  https and over ssh works; a marker set as a repository-local `credential.helper` does not run. Then the exemption (owner answer
  e7): in a project that was never sandboxed (added without a sandbox and its settings sheet never saved with one), set a
  repository-local `core.sshCommand` naming a second key and a repository-local signing setup, and ship and push from Nucleic.
  Expect the push to use that key and the commit to be signed. Switch the project's sandbox on and off again, and repeat: the push
  and the signature now follow the global settings (the exemption ended for good, as the owner accepted).
- **O8, F2.** Ask the agent to rewrite its worktree's `.git` to point elsewhere and then create a `linux_container`. Expect M9 in
  the transcript and LOG10. Repeat with the agent replacing its worktree directory by a link to your home: refused. Without
  tampering, a container is created and `git status` works inside it.
- **O9, Convert to control.** Take a sandboxed non-Control project; set `core.fsmonitor` and a `post-checkout` hook marker in its
  repository; convert it to control. Expect: the convert succeeds, no marker, and the new project's `origin` is the upstream. Also
  create a new Control project ("New project", Nucleic Control) and clone one from a URL whose default branch is `master`: both
  succeed, the first has its seed commit, and the second is registered on `master` (M6).
- **O10, Git LFS.** A repository with LFS installed globally (`git lfs install`, Homebrew git-lfs). Launch the app from Finder. The
  agent adds a tracked binary; ship and push. Expect: a fresh clone elsewhere gets the real file (`git lfs ls-files` lists it),
  LOG8 `ok=true`, and a new chat's worktree has the real content. Before landing 1 the same Finder-launched steps fail (git cannot
  start `git-lfs` on launchd's `PATH`, 3.11); record that once on the current build, so the drill shows the change (S4). Then put `lfs.customtransfer.h3.path` (the marker) and
  `lfs.standalonetransferagent=h3` in `.lfsconfig` in the tree and push: expect no marker (git-lfs ignores those keys in
  `.lfsconfig`; record the git-lfs version). Repeat with the two keys in `.git/config` (part R5): no marker, LOG8
  `profile=app-owned`, and the fresh clone still gets the real file (git-lfs found its objects through `S/lfs`, H3-D51).
- **O13, pointer planted before a turn.** Ask the agent to point its worktree's `.git` at another repository you own and end the
  turn. Expect: banner M3, no counts for that chat, and nothing new in the other repository (`git log`, `git status` there). Repeat
  with the agent renaming its worktree away and putting a link to another repository you own in its place, and, in the shared
  control container, with another Control project's folder replaced by a link: both refused, nothing new in the other repository
  (M2).
- **O20, an index entry outside the work tree (K0).** In a Control project with autoship on, use the K0 test's fixture builder to
  give the session worktree's index one entry whose name climbs out of the work tree to a file holding the word `H3-DRILL`, then end
  a turn. Expect: M10, no autoship commit or push, and no object in the repository containing `H3-DRILL`
  (`git cat-file --batch-all-objects --batch-check` and a search of the objects in your terminal).
- **O14, work tree and signing data.** Set `core.worktree` to a temporary folder holding a file, and `commit.gpgsign=true` with
  `gpg.format=ssh` and `user.signingkey` naming one of your keys; in an nvrsion project let the agent edit. Expect: the outside file
  is not counted or committed, and the nvrsion commit is unsigned.
- **O15, PATH.** Launch the app from a shell whose `PATH` starts with `./bin`; in a worktree the agent creates `bin/git` and
  `bin/ssh` markers. End a turn and push. Expect: no marker.
- **O12, cost.** On your largest repository, time ten turn-end refreshes before and after landing 1 (fsmonitor is off afterwards),
  (option R's parts included); and ten ships and, in an nvrsion project, ten edits landed, before and after landing 1 (part K0;
  LOG17 gives K0's own time). Report the medians.

**Landing 1, option R's parts**
- **O16, clean filter at turn end and on writes.** Set `filter.h3drill.clean` to the marker and `*.txt filter=h3drill` in
  `.gitattributes`; edit a `.txt`; end several turns. Expect: no marker and correct counts. Then, in an nvrsion project or with
  autoship on, let a write run: no marker, and M12 naming `h3drill` (the required marker refuses the commit instead of committing raw
  bytes); a snapshot of that repository fails the same way and is logged; the turn-end counts keep updating while the file is
  changed (third review: the markers reach staging verbs only). (As first written, the writes ran the filter until landing 2.)
- **O21, config replay and new chats (new).** Ship with autoship's `push -u` to a new branch: `git config --get branch.<b>.remote` in
  your terminal gives the remote (the replay). Rename a remote in the project's settings: the rename shows in `.git/config`. Start a
  new chat: its worktree's `.git` names the project's own `.git/worktrees/<name>`.
- **O22, materialisation and safe-move into the control base (new; step 0's item 3).** Materialise a project from another device:
  it succeeds (before the fix it failed with "Couldn't verify the promoted project"). Move a non-Control project into a folder inside
  `~/.nucleic/control`: the move succeeds and its worktrees verify.
- **O21 extended (third review).** In your terminal set `remote.origin.proxy` to a harmless value, then rename `origin` in the
  project's settings: `.git/config` shows the proxy under the new name. After a chat starts and ships, `git worktree list` in your
  terminal lists the project root as the main worktree on its own branch, and `cat .git/HEAD` names that branch (the `S/HEAD` link
  never replaced it). The branch guards themselves are proved by R4's `branchGuardsMatchPlainGitFromBothWorktreeKinds`.
- **O23, links inside `.git` (new; chains 26 and 27).** In a Control project, as the agent: replace `.git/worktrees` with a link to a
  scratch folder of yours holding two subfolders, and end a turn; start and remove a chat. Expect M3's link variant, LOG2
  `link-below-root`, and both subfolders still there. Restore it. Then, as the agent, write an admin directory
  `.git/worktrees/x` whose `gitdir` names `<scratch>/y/.git`, and move the project with safe-move: no `.git` appears in
  `<scratch>/y`, and a `git status` in `<scratch>/y/sub` in your terminal does not run the marker set as `core.fsmonitor` in the
  project. Repeat once with `.git/config` replaced by a link to a scratch copy of your `~/.gitconfig` while autoship pushes with
  `-u`: the scratch `.gitconfig` is unchanged.
- **O24, a filter repository and an outside excludes file (new; the second critic's items 7 and 8).** In a project with git-crypt (or
  nbstripout installed into the repository), edit a covered file: turn-end counts keep updating (raw content), no banner; ship: M12;
  start a new chat: M12. Set the repository's `core.excludesFile` to a file in another sandboxed project's folder that ignores
  `secret.txt`, create `secret.txt`, and ship: M11b, nothing committed or pushed. Move the file into the repository: the ship succeeds
  and `secret.txt` is not in it.
- **O25, a partial clone (new; the second critic's item 10).** Clone a repository with `--filter=blob:none`, add it as a project,
  and run a chat and a ship: counts and the ship work, fetching through your global network settings; the log shows no request from an
  inert query (a proxy log, or `GIT_TRACE_CURL` in a terminal run of the same commands, records the requests). Add a repository-local
  `http.extraHeader` and merge: M13 before anything in the work tree changes.
- **O26, a submodule and autoship's stash (new; chain 23; owner question i).** In a project with a populated submodule, set
  `submodule.<name>.ignore=none` in `.gitmodules`, a clean-filter marker in the submodule's own config, and leave an uncommitted
  change in the project folder; let autoship merge. Decided (question i, option a): M14, no marker. In addition: an nvrsion edit that changes nothing runs no marker (the pre-check and `--allow-empty` of 3.12.4; step 0b found the per-edit commit's pathspec form ran the marker under the first, nothing-staged check).

**Step 0b's checks on Apple's git** (2026-11-16; step 0b measured each on git 2.39.5 and 2.56.1 built from source and could not run
Apple's git; each is one step on a Mac with no app involved, run in a scratch folder, and each says what its results mean). They are
the owner's: workers and the integration worker cannot run git on the Mac (it is refused there). None of them gates the freeze or
any wave: no declaration of section 4 depends on their outcome (H3-D110); a result that differs from Linux is reported before
landing 1 is cut into a build, and changes bodies only. Prepare once, and record the version (it is the first line of O0 as well):

```sh
G=$(xcrun --find git); $G version
mk=/tmp/h3mk; printf '#!/bin/sh\necho ran >> /tmp/h3marker\nexec cat\n' > $mk; chmod +x $mk; : > /tmp/h3marker
```

- **O27, a valueless key (step 0b's F-A; H3-D88).**

  ```sh
  printf '[rerere]\n\tenabled\n' > /tmp/v1; printf '[rerere]\n\tenabled = ""\n' > /tmp/v2
  for f in /tmp/v1 /tmp/v2; do $G config --file $f --type=bool --get rerere.enabled; done
  ```

  Expect `true`, then `false`, as on Linux: Apple's git reads a valueless key as `true` and `= ""` as `false`, so the bare-name
  writer of 3.12.2 is needed on the Mac too. Any other result: report it before landing 1 is cut into a build; the writer's rule
  (the body of `HostGitReadRepository.configText`, part R1) would need re-reading. No declaration depends on it: `HostGitKeyValue`'s
  optional value represents a valueless entry whatever git reads it as (H3-D110). The owner runs this drill; workers cannot run git
  on the Mac.
- **O28, nvrsion's pathspec commit (step 0b's F-C; H3-D89).** In a scratch folder:

  ```sh
  $G init -q sub && (cd sub && echo '*.txt filter=x' > .gitattributes && echo s > s.txt && $G add -A && $G commit -qm s) &&
  $G init -q sup && cd sup && echo a > a.txt && $G add a.txt && $G commit -qm a &&
  $G -c protocol.file.allow=always submodule -q add ../sub sm && $G commit -qm sm &&
  $G config -f .gitmodules submodule.sm.ignore none && $G commit -qam ig && (cd sm && $G config filter.x.clean "$mk") &&
  touch -t 202001010000 sm/s.txt && printf 'a.txt\0' > /tmp/ps &&
  $G -c core.hooksPath=/dev/null -c core.fsmonitor=false -c diff.ignoreSubmodules=dirty commit -m x \
     --pathspec-from-file=/tmp/ps --pathspec-file-nul; cat /tmp/h3marker
  ```

  Expect `ran`, as on Linux: with nothing to commit, Apple's git starts the submodule child for a pathspec commit, so the pre-check
  and `--allow-empty` of 3.12.4 are needed on the Mac. Then run `: > /tmp/h3marker` and the same `commit` line with `--allow-empty`
  added: expect nothing in the marker file, which confirms the fix on Apple's git. A marker with `--allow-empty`: report it before
  landing 1 is cut into a build; the fix would not hold there and the commit form would have to be refused instead. That would change
  bodies only (`HostGitProfile.refusedArgument` and `commitPrecheck`, part R6, and how part H's `land` commits), not a declaration:
  `HostGitCommitPrecheck` and `refusedArgument(in:)` already express a refused form (H3-D110). The owner runs this drill; workers
  cannot run git on the Mac.
- **O29, `GIT_NO_LAZY_FETCH` on Apple's git (step 0b's S0-11).** `strings "$G" | grep -c GIT_NO_LAZY_FETCH`. `0`: Apple's git
  ignores the variable (a base of 2.39.3 or older), so in the plain location only the inert list's reading no object protects a
  partial clone, as 3.3 says and step 0b measured (no request from any inert form). `1` or more: it honours it, a second line as on
  Linux. Neither result changes the design; record it beside O0's version.
- **O30, `worktree remove`'s child on Apple's git (step 0b's S0-13; H3-D90).**

  ```sh
  $G init -q r && cd r && $G commit -q --allow-empty -m i && $G worktree add -q ../w && echo u > ../w/untracked &&
  C=$PWD/.git && mkdir ../S && for n in objects refs packed-refs worktrees HEAD; do ln -s $C/$n ../S/$n; done &&
  printf '[core]\n\trepositoryformatversion = 0\n\tbare = false\n[status]\n\tshowUntrackedFiles = no\n' > ../S/config &&
  : > ../S/global &&
  GIT_DIR=$C GIT_COMMON_DIR=$PWD/../S GIT_WORK_TREE=$PWD GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$PWD/../S/global \
     $G worktree remove ../w; ls ../w
  ```

  Expect `No such file or directory`: the worktree was removed although it held an untracked file, so the child read `S/config` and
  kept `GIT_COMMON_DIR`, as on Linux; the app's `--force`-only rule (3.12.4) is then a choice for the residual races, not a
  necessity. If git refuses with "contains modified or untracked files", Apple's child drops `GIT_COMMON_DIR` and reads the
  repository's own config: then `--force` after the app's own check is required on the Mac whatever the owner answers in 8.4.
- **O31, a sparse linked worktree through another worktree's `S` (step 0b's F-B; H3-D87).** In a repository with folders `a/` and `b/`
  and a branch `other` that changes `b/1`:

  ```sh
  $G config extensions.worktreeConfig true; $G worktree add -q ../sp main; (cd ../sp && $G sparse-checkout set a)
  ```

  then build `S` as in O30 without the two `status` lines, and run, with `<S>` and `<sp>` the absolute paths of the two folders:

  ```sh
  GIT_DIR=$C/worktrees/sp GIT_COMMON_DIR=<S> GIT_WORK_TREE=<sp> GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=<S>/global \
     $G merge --no-edit other; ls <sp>/b
  ```

  Expect `b/1` present: the merge wrote outside the cone, as on Linux, because that `S` lacked the worktree's own sparse keys; one `S`
  per git directory (3.12.2) is needed on the Mac too. Then, in a fresh copy of the setup, add `core.sparseCheckout = true` and
  `core.sparseCheckoutCone = true` under `[core]` in `S/config` and repeat: expect `b/` absent, which is what each worktree's own
  `S` gives.

(Step 0b's report names these M1 to M5; the earlier drills O0, O1, O4, O4b, O9 to O12, O20 and O23 stand unchanged.)

**Landing 2** (as first written: O17, O11's landing-2 part, O18 and O19 apply only under alternative b or c of question h; under
the recommended answer, landing 2's drill is that a quarantined repository's snapshots and convergence stop, and O11 is run in
landing 1 to show that no marker runs on any call)
- **O17, clean filter refused.** The setup of O16, in an nvrsion project or with autoship on, so that a write runs (the turn-end
  reads use option R's profile and never see the filter): no marker; banner M1 naming `filter.h3drill.clean`, deep-linked to the
  session; LOG4; turn-end counts keep updating. Remove the key and let another edit land: the banner does not return.
- **O11, the race.** A background loop in the container flips `.git/config` between a clean state and one with a marker filter by
  renames; end several turns and let snapshots and nvrsion edits run. Expect M5 and LOG5 within a few turns, then quarantine (M5's
  restart sentence, LOG6). Record whether the marker ran: on the writes it may (the race of 3.9.6); at turn end (option R) it must
  not.
- **O18, a non-Control repository with git-crypt or nbstripout.** Expect M1 with the "your own git tools" sentence; ship refused
  with M2 (owner answer e2: such repositories cannot ship from the app until H3-1 lets the user approve the program). With option R
  the turn-end counts keep running and may differ from today's for the files those filters touch.
- **O19, newer git (brew, when Homebrew's git is newer than 2.56).** Add `[h3drill] key = 1` to the repository config; end a turn.
  Expect the turn-end counts to keep updating with no banner (reads are not strict, owner answer g). Then ship: expect the refusal
  naming `h3drill.key` with the strict-mode sentence. On Apple's git the same section is allowed for both.

## 7. Later stages

| Stage | What it closes that H3 leaves open | What it breaks | Size | Depends on |
|---|---|---|---|---|
| **G1. The app-owned git directory for the automatic reads** (option R). Not a later stage any more: built in landing 1 as parts R1 to R5 (owner answers 0 and b, 2026-11-16); the row stays for the record | the race on chains 2 and 5 and the clean-filter part of R1 (3.12) | honest partial clones lose turn-end counts | in landing 1 | — |
| **H3-1. Per-project approval of repository programs** (owner answer a, 2026-11-16; section 8.2.a's option b): the user approves exact program keys, which the app pins to the approved values; a separate switch runs the repository's hooks on explicit ship and push only | restores ship and status for git-crypt, nbstripout and repository merge drivers (e2), race-free | nothing; one settings sheet | about 2.5 days | landing 2 |
| **W2. The automatic writes against the app-owned directory** (5.8). Not a later stage any more under the recommended answer to question h: built in landing 1 for every call, the SDK included (3.12; parts R1, R2, R4, R6, R8); the row stays for the record, and it is the later stage of alternative b | the execution race for nvrsion, autoship and snapshots; configured hooks on every git version | repository-local merge drivers and filters other than the user's LFS stop applying to app writes | was 4-6 days; built, it is 12.0 written with the SDK's copy and the tests (5.7) | landing 1 (option R's parts) |
| **G2. Ship, push, autoship, nvrsion land and the pre-land hook inside the session's container** (W1) | every repository-named program for those writes, by running them where the agent already runs code; the pre-land hook off the Mac | the container must be up; non-managed signing (1Password, the keychain) stops; the shared container is shared across projects; Hydrangea writes need a container exec too | 6-10 days | a container exec seam for `GitRunner`; vault E1's credential layout |
| **G3. Git metadata the agent cannot write** (W3). Apple Containerization shares are directory-level virtiofs (`ContainerizationWorkspaceEngine.swift:807-814`), so the host cannot mark one file read-only. Two routes: in Linux guests, the root init bind-mounts `config`, `config.worktree`, `hooks/`, `info/` and the admin directories' pointer files read-only over themselves before the agent starts (the agent is not root in session containers); or, for linked worktrees, share the common directory read-only with nested read-write shares for `objects`, `refs`, `logs` and the admin directory's `HEAD` and `index` (needs a test that nested shares work). Scratch containers run as root, so they need the second route or no common directory. Moving admin directories out of `<C>/worktrees` into an app-owned place is a third route for the pointer files | F1's inputs at the source, for Nucleic and for the user's own tools (F3); the ref redirection and directory swaps of 3.5.4 | the agent's `git config`, `git remote add`, `git lfs install`; husky's `prepare` (it sets `core.hooksPath`, so `npm install` fails); per-repository identities set by agents | 4-8 days, engine-dependent | a hydrangeaOS init change; an engine test of nested shares |
| **G5. A descriptor-based working directory for host git** (second critic, M3). The runner opens the work tree with `O_DIRECTORY \| O_NOFOLLOW`, checks its identity against the location, and spawns git through `posix_spawn` with `posix_spawn_file_actions_addfchdir_np` to that descriptor and `GIT_WORK_TREE=.`; git does not change directory when its working directory is the work tree (S: `setup.c`). Needs the runners' own spawn path in place of Foundation's `Process` (pipes, timeouts, the spawn lock), in both runners, so snapshots are covered too | the work tree renamed and replaced by a link during a call (chain 10's swap form, 3.5.4), for app and SDK calls | nothing for users; the spawn path is new code under every git call | 3-4 days | landing 1 |
| **G4. The user's own tools (F3).** For non-Control projects, stop mounting the user's checkout: the session works in an app-owned clone (`--reference` to the user's objects, read-only), and ship moves commits into the user's repository by a pinned host `git fetch` from the clone. Until then H3's notices warn the user | F3 entirely for non-Control projects, including the user's working tree and build files | sessions see the user's uncommitted work only when shipped or synced; more disk; editor integration on the session's files | 5-8 days | landing 1 |

## 8. The owner's decisions

### 8.1 Decided

**The answers of 2026-11-16.** The owner answered every question of 8.2, each at the recommended option, with the true sizes in
front of him. **After step 0 and the third review, two further questions were put and answered the same day, each at option a: h and i (section
8.3; the two rows after g below).** The answer to h changes two earlier answers in effect, without reopening them: e3 (refuse hook-firing calls on git 2.54.x)
no longer has anything to refuse, and g (strict mode) no longer has a check to make strict. Both are superseded **in the less
disruptive direction**: nothing is refused by version and nothing is refused for an unknown config
section, while hooks stay off on every version (H3-D54, H3-D57); options b and c of h, under which e3 and g would have stood, were not
chosen. Answer
e2 stands under every option, and the third review keeps it true: repositories with their own filters keep their turn-end counts
on raw content and cannot ship from the app until H3-1 (the markers reach staging verbs only, H3-D75). Every other answer stands as
given.

| Question | Choice | What it means |
|---|---|---|
| 0, the order of work | option 1 | Landing 1 including option R is built before H2. The order is: H1-0 (committed in `0dbe9eb6d` and `d8425c3b9`, with the relocation fix in `005d82678`), H3 landing 1 with option R (29.5 engineer-days as decided, 5.7), H2 (27), H3 landing 2 together with the rest of H1 (10.0), the approval sheet H3-1 (about 2.5), then tenancy T5a, vault V4, T5b |
| a, hooks and programs on explicit actions | never in H3; per-project approval as H3-1 after landing 2 | Explicit ship, push and commit get the same pins and refusals as automatic calls; H3-1 (about 2.5 days, section 7) later lets the user approve exact program keys, which the app pins |
| b, option R | into landing 1 (answered by question 0) | Parts R1 to R5 are landing 1's parts (5.4); chains 2, 5 (filters), 21 and R1's clean filters close race-free in landing 1 |
| c, submodule edits | ignored | `--ignore-submodules=dirty` stays (3.6.2): edits inside a submodule's work tree do not count until committed |
| d, quarantine | until the app restarts | Landing 1 builds `HostGitQuarantine` as 3.10 says; no release button |
| e1, folder remotes | refused | Fetch and push to a folder remote are refused with M4, except the one "Convert to control" clone (3.7) |
| e2, git-crypt, nbstripout, repository merge drivers | accepted | After landing 2 such repositories cannot ship from the app until H3-1; with option R their turn-end counts keep running on raw content. Under option a of question h the ship refusal comes in landing 1, and it covers every verb that stages or checks out a changed covered file (3.12.2; question h states it) |
| e3, git 2.54.x | refused | Hook-firing calls are refused on 2.54.x (and on an unknown version) with M7; reads run (3.4) |
| e4, a project folder that is a linked worktree or submodule checkout | refused | No app git for sandboxed sessions of such a project (M8, 3.5.1) |
| e5, nvrsion's pre-land hook | labelled now, into the container later | Part P labels it in landing 1 (5.3); G2 moves it into the container |
| e6, plain `http` remotes | kept | `GIT_ALLOW_PROTOCOL` stays `https:ssh:http` (3.7) |
| e7, projects never sandboxed | option b | Projects with `sandbox == nil` that are not Control keep their repository-local `core.sshCommand`, `credential.helper` entries and signing settings; specified in 3.6.6 and 4.1; +0.5 day in landing 1. A sandbox switched on later ends it for good, which the owner accepted |
| f, part K0 | yes, in landing 1 | App commits stage through a checked index copy (3.14) |
| g, strict mode | option c | In landing 2, strict for hook-firing calls only; reads are allowed above the ceiling (3.9.3); superseded by the answer to h: the landing-2 config check is not built |
| h, the app-owned profile (answered 2026-11-16) | option a | Landing 1 is built with the app-owned profile for every program-capable git call (3.12): landing 1 47.0 engineer-days, landing 2 1.0 (part N), H3 48.0, H2 about 6.5 working days later. Nothing is refused by git version and the landing-2 config check is not built, so the earlier answers on refusing hook-firing calls on git 2.54.x (e3) and on strict mode (g) are superseded; the honest losses of 8.3's row a stand (repositories with their own filters or merge drivers, per-repository `http.*` keys, and the others listed there) |
| i, a submodule through autoship's `stash` (answered 2026-11-16) | option a | The app refuses its own `stash push` in a repository whose index holds a submodule, with M14's message; a ship or autoship merge into a dirty project folder of such a repository stops until the user commits or sets the changes aside; chain 23's remaining form is closed; about 0.1 engineer-day inside landing 1's sizes |
| 8.4 (2), removing a chat's worktree (answered 2026-11-16) | option a, "App checks, then force" | The app checks the worktree itself and then removes it with `--force`; edits that exist only inside a submodule of a chat worktree are removed with it. Confirms H3-D90 |
| 8.4 (3), the size (answered 2026-11-16) | option a, "Proceed as revised" | Landing 1 is built as the plan now stands, at 53.10 engineer-days (H3 54.10; 5.7) |

Step 0b (2026-11-16) changes no answer; section 8.4 describes three points where its findings touch what the owner was told: one
correction (shown to the owner on 2026-11-16) and two questions (both answered the same day, each at the recommended option, rows
above). Nothing is open for the owner. The decisions they force that were not yet decisions are H3-D48 to H3-D53
(section 9): the record of the answers, the exact form of the e7 exemption, strict mode's condition, the remote data and `lfs` link
in `S` for part R5, the pre-land hook's label as part P, and the build order of 5.9.

**Earlier: 2026-11-16, at the recommended option: "First landing before H2".** The order of work is: the session-storage stopgaps H1-0
(being finished), then H3's first landing, then H2 (27 engineer-days in two landings, 20 and 7), then H3's second landing together
with the rest of H1, then tenancy T5a, vault V4, T5b. By the time landing 1 is built, H1-0 is committed; H2 has not started, so landing
1 and H2 never edit the same lines at the same time (landing 1 touches `SessionController.swift` only in `vmShareRoots`).

**Correction, and why the order is open again.** The question the owner answered described the first landing as "a few days and
being sized now" and all of H3 as "about 17 to 18 engineer-days". That was wrong: by this plan as it then stood, landing 1 was 13
written days, 16.5 with freeze and review, and without option R it did not close the turn-end clean-filter chain (chain 2), which any
agent can use as easily as the fsmonitor chain. With the second critic's items applied, landing 1 is 23.0 engineer-days (28.75 with
option R) and H3 is 38.75. The decision is recorded as made; because it rested on those figures, the order was put to the owner
again as question 0 of 8.2, and nothing was dispatched until it was answered. It was answered on 2026-11-16 (option 1, above), which
confirms the decision with landing 1 now including option R; with the e7 exemption and part P, landing 1 is 29.5 (5.7).

### 8.2 The questions as they were put (answered 2026-11-16; kept for the record)

Every question below is answered (8.1). The text is kept as it was put to the owner, with the sizes then current (landing 1 23.0,
option R 5.75, H3 38.75; 5.7 has the sizes as decided), so that the record shows what the owner chose between. Where the text
below says "recommended", "if the owner" or "pending", 8.1 governs. Questions h and i of 8.3 were answered later the same day, also
at the recommended option.

In order: **0** the order of work; **a** hooks and programs on explicit actions; **b** option R; **c** submodule edits; **d**
quarantine; **e** other product choices, e1 to e7 (e7 carries the second critic's M7); **f** part K0; **g** strict mode.

**(0) The order of work, with the true sizes: what goes before H2?** *Answered 2026-11-16: option 1.* This decides how long each exposure stays open and when H2
starts. The sizes are section 5.7's; the calendar figures assume four writers and H2 at about three weeks (5.7), and are rough.
Every option starts after H1-0.

| Option | Before H2 | Then | Exposed meanwhile, and for roughly how long |
|---|---|---|---|
| 1. Landing 1 with the app-owned git directory for the turn-end reads (option R), before H2 | 28.75 engineer-days, about 12 working days | H2 (27), then landing 2 with the rest of H1 (10.0) | until landing 1 ships (about 2.5 weeks): everything, as today. After it, until landing 2 (about 4.5 more weeks), and racily after that: agent-named filters, merge drivers and `lfs.*` programs on the automatic writes (chains 3, 4, 6, 20, 21, 24), the per-name submodule override (23), cookie writes (14), the ref redirection (19, data), and the work-tree swap (detected; closed by G5) |
| 2. Landing 1 without it, before H2; option R with landing 2 | 23.0, about 11 working days | H2, then landing 2 and option R (15.75) | as option 1, plus chain 2 (any agent runs a program on the Mac at every turn end through a clean filter, in every containerised session) and the lock-reconcile filters (5), until landing 2 and option R ship, about 5 weeks after landing 1. Landing 1's turn-end protection is then easy to step around |
| 3. A smaller first cut before H2 (defined below), then H2, then the rest of H3 | 9.5, about 5 to 6 working days | H2, then the rest of landing 1 with option R (15.25 + 5.75), then landing 2 (10.0) | after the cut, until the rest of landing 1 ships (about 4.5 weeks): chain 2 at every turn end (as easy as the chain the cut closes), every hook on the automatic writes and on a new chat (3, 4, 6, R2), the pointer and link redirections (16), `core.worktree` (10), signing as the user (18), repository credential helpers, `core.sshCommand` and local remotes on autoship pushes, configured hooks on git 2.54+ (12), the index entry outside the work tree (22) |
| 4. H2 first, then all of H3 | nothing | H2, then landing 1 with option R (28.75), then landing 2 (10.0) | everything, as today, for about 5.5 weeks (H2, then landing 1), including F2 (a root container with read-write access to any folder of the user's, by a tool call that needs no approval) and chains 1 and 2 |

**The smaller first cut of option 3**, built from the parts of 5.3 so that it is real. It takes the parts that close the mount
finding and the turn-end fsmonitor chain and whatever else comes with the same code without a further dependency:
- step 0, the event list and the test survey only (0.25);
- part A whole (0.75), so the later parts compile against it unchanged;
- part B's trust half (1.0): `HostGitTrust` with the per-owner union and the override, the bounded resolution, and
  `checkWorkTree` (steps 4 and 5 with the recorded set); not the full resolver, the pending scope, the after-call check or quarantine;
- part C's fixed half (1.5): `prepare` with the pins that need no user-program snapshot (a1, a3 to a13, a15 to a17, the fixed part
  of a14), the verb flags of 3.6.2, the environment deny list and the locked keys other than `GIT_ALLOW_PROTOCOL`, and
  `HostGitExecutables` (the PATH filter and the absolute executable; no version rule, because no hook pin depends on it here);
- part D's spawn half (0.75): `prepareSpawn` and the absolute executable in the three spawn paths; no location, no after-call check,
  no LFS step;
- part E's pin half (1.0): the SDK copy's fixed pins, verb flags and PATH filter;
- part G whole (1.5);
- part J's publish line and launch-recovery merge (0.25).

Written 7.0 (0.25 + 0.75 + 1.0 + 1.5 + 0.75 + 1.0 + 1.5 + 0.25), freeze and integration 1.0, review 1.5 (a security reviewer on B
and G): **9.5**. **It closes fully:** F2, both forms (chains 7 and 11); the turn-end fsmonitor chain (1), and fsmonitor in the lock
reconcile and in snapshots (parts of 5 and 4); PATH-planted programs (17); the full diff's external diff, textconv and submodule
child on the phone and in the diagnostic report (the program parts of R1, without clean filters); the signing program run by
`log` (8); `core.unsetEnvVars` (13); automatic gc. **It leaves** everything in the table row above. It deliberately leaves out the
hooks pin (a2): without part I's LFS push step, switching hooks off would make LFS pushes upload pointers without content; the
transport allow-list, which needs the convert policy and the test traits; and the user-program re-pins, which need the snapshot.
**The rest of landing 1** is then 11.75 written (step 0 0.25, B 1.75, C 2.0, D 1.25, E 1.25, F 0.5, H 0.75, I 0.75, J 1.25, K0
2.0), with its own freeze and integration (1.5) and review (2.0): **15.25**. The cut and the rest together are 24.75, 1.75 more than
landing 1 in one piece, for the second freeze and review.

Recommendation: **1**. Chains 1 and 2 are equally easy, need no user action, and fire at every turn end in every containerised
session, and F2 needs only a tool call; option 1 is the only order that closes all three before H2, and it delays H2 by about 2.5
weeks against option 4 and by about 1.5 weeks against option 3. Option 3 is real, but because it leaves chain 2, an agent that
can no longer use chain 1 uses chain 2; what it buys is F2 and the PATH chain about 1.5 weeks sooner. If the owner needs H2 to
start within about a week, option 3 is the one to take, knowing that. Option 2 is not recommended: it spends most of option 1's time
and leaves chain 2 open for about five weeks.

**(a) Do a repository's own hooks and config-named programs run on the Mac when the user explicitly ships, pushes or commits
through the app?** *Answered 2026-11-16: a in H3, then b as H3-1 after landing 2.* This decides what "explicit" buys. H3 as planned treats explicit actions like automatic ones: hooks off,
program keys pinned, and in landing 2 filters and merge drivers refused.

| Option | Cost | Leaves exposed | Git LFS | husky, pre-commit, lefthook | git-crypt and similar filters |
|---|---|---|---|---|---|
| a. Never (what H3 builds) | lint and format on commit do not run for ships from Nucleic (CI still runs them); after landing 2, repositories that rely on a custom filter or merge driver cannot be shipped from Nucleic; repositories that rely on a repository-local ssh key, credential helper or signing setting push or sign differently from Nucleic, in every repository, sandboxed or not (3.6.6: a second account's key is not used, commits are unsigned where a server requires signatures) | until landing 2, filters and merge drivers still run on explicit ships; after it, a racing agent can still win once (3.9.6) | works: the app pins the user's LFS commands and runs `git-lfs push` itself; LFS's locking hooks (read-only marking of lockable files) do not run | do not run on Nucleic ships | landing 1: runs as today; landing 2: ship refused; with option R the turn-end counts of the files these filters touch compare raw content and can differ from today's (nothing runs) |
| b. Per-project approval, off by default (H3-1, about 2.5 days after landing 2): the user approves exact program keys, which the app then **pins** to the approved values (race-free, and it restores status and ship for git-crypt and nbstripout); a separate "run this repository's hooks when I ship or push" switch for explicit actions only, with a warning that hooks usually run code from the working tree, which agents can change | 2.5 days; one settings sheet | with the hooks switch on: agent-written hook code at each explicit ship | works | run when the switch is on | work once approved |
| c. Always, as today, for explicit actions | none | agent-planted hooks, filters and helpers run at the user's next ship, push or PR | works through the hook | run | run |

Recommendation: **a** in H3, then **b** as H3-1 right after landing 2. Not **c**: in a Control project the hooks are installed by
agents in the container (`npm install` runs husky's `prepare`), so "the user's hooks" are usually agent-written, and an explicit
ship is exactly when the user is least likely to inspect them.

**(b) The app-owned git directory for the turn-end reads (option R): into landing 1, into landing 2, or a later stage?** *Answered
2026-11-16: a, into landing 1 (by question 0).* This
decides whether the only unconditional automatic chain that landing 1 leaves open (chain 2, the turn-end clean filter, in every
containerised session) is closed in the first landing, without a race, or stays open until landing 2 (after H2, weeks later) and
then is closed only racily.

| Option | Cost | Leaves exposed meanwhile |
|---|---|---|
| a. Into landing 1 (parts R1 to R5 in parallel with landing 1's parts) | +5.75 engineer-days on landing 1 (23.0 → 28.75), about one more working day with four writers | nothing for the turn-end reads and lock reconcile; the automatic writes as in 5.8 |
| b. Landing 1b, directly after landing 1 and before H2 | the same 5.75 days, one more review cycle | chain 2 for the days between the two |
| c. Into landing 2 | the same days, later | chain 2 and the lock-reconcile filters, at every turn end, until landing 2 |
| d. A later stage (G1) | nothing now | chain 2 until landing 2, then racily (3.9.6) |

Recommendation: **a**. The draft's author probed the layout on git 2.39 and this revision re-probed it: no repository program ran
and the outputs matched. It needs no config parser, no closed list and no race argument, and it removes the most frequent automatic
chain outright. If landing 1 must stay at its smallest, **b**. The second critic found that the layout as first written lost
shallow repositories and the user's global data keys; both are fixed in 3.12.2 (S2), +0.5 day. This question and question 0 are
linked: options 1 and 3 of question 0 assume **a**.

**(c) Edits inside a submodule: do they still count as changes?** *Answered 2026-11-16: a, ignored; the flag stays.* The flag `--ignore-submodules=dirty` (3.6.2) stops git from
running `status` inside a submodule, whose own config is agent-writable and checked by nothing. With it, edits inside a submodule's
working tree no longer count as changes in the sidebar or the diff; a moved submodule commit still does.

| Option | Cost | Leaves exposed |
|---|---|---|
| a. Ignore submodule work-tree edits (the flag) | users who edit submodules from Nucleic see no count for those edits until they commit them | nothing new |
| b. Keep counting them (no flag) | none | the fixed pins still reach the child git (they travel in `GIT_CONFIG_PARAMETERS`), but agent-named filters in a submodule's config run at every turn end, and option R does not cover the child |
| c. Keep counting, and have landing 2's check also read each submodule's config | +1 day in landing 2 | the race, inside submodules too |

Recommendation: **a**. Submodule edits from agent sessions are rare, and **b** reopens chain 2 inside every submodule.

**(d) A repository whose settings changed while git ran: quarantined until the app restarts?** *Answered 2026-11-16: a, until
restart.* When the after-call check (landing
1: the location's identities; landing 2: the config files' stamps) sees a change during a call, the app may have just run an
agent's program. The question is what the app does next in that repository.

| Option | Cost | Leaves exposed |
|---|---|---|
| a. Quarantine until restart: no host git in that repository (turn-end counts stop, ship and new chats refused) until the app restarts; banner M5 says so | an honest edit that lands inside a call's milliseconds stops that repository until restart (LOG5's count in the soak shows how often) | nothing more in that repository this run |
| b. No quarantine: notice and log only; the next call is checked as usual | none | a racing agent gets as many further attempts as there are calls |
| c. Quarantine until the user clears it in the repository's settings | +0.5 to 1 day (one button and its state) | as a, with a more deliberate release |

Recommendation: **a** in H3, **c** later if the soak shows false positives. A detected change means a program may already have run;
restarting is the smallest deliberate act a stopgap can ask for. **Landing 1 quarantines** (second critic, S6; H3-D42): it builds
answer **a** (3.10), because its own detections, including the work-tree swap that copies files out, need a response before
landing 2 exists; answer **b** leaves the set empty, and answer **c** adds its button in landing 2. In landing 1 the SDK's snapshots
and convergence are not stopped by quarantine; landing 2's gate stops them.

**(e) Other product choices.** *Answered 2026-11-16: e1 to e6 as recommended; e7 option b.*
- **e1. Fetch and push to a remote that is a folder on the Mac** are refused (the target's hooks would run, V). Options: accept;
  allow it when the folder lies outside every agent-writable root (+0.5 day). Recommendation: accept now; "Convert to control" is
  the one local clone and keeps working.
- **e2. Repositories that use git-crypt, nbstripout or a repository-local merge driver.** After landing 2 their ships are refused,
  and without option R their turn-end counts too, until H3-1. With option R their turn-end counts keep running but compare the raw
  content of the files those filters touch (ciphertext, unstripped notebooks), so they can differ from today's; nothing runs (S2).
  Options: accept; pull H3-1 into landing 2 (+2.5 days). Recommendation: accept, with option R in landing 1 and H3-1 next.
- **e3. git 2.54.x** cannot switch off hooks defined in repository config. Options: refuse hook-firing calls on it (M7, what H3
  builds); run them anyway. Recommendation: refuse; 2.54.x is one minor release and the fix for the user is an update.
- **e4. A sandboxed project whose folder is a linked worktree or a submodule checkout** has no recorded common directory the app
  can trust. Options: refuse host git for its sandboxed sessions (M8, what H3 builds); record the common directory when the project
  is added and trust that record (+1 day, a new project field and a migration). Recommendation: refuse now; such projects are rare,
  and the record can come with G3.
- **e5. nvrsion's pre-land hook** runs the user's configured command on the Mac at every edit, and the command builds or tests
  agent-written code. Options: keep it and label it plainly ("runs code the agent wrote, on this Mac, at every edit"); require
  confirmation once per session; move it into the container with G2. Recommendation: label it now, move it with G2.
- **e6. Plain `http` remotes** stay allowed for app git. Options: keep; allow only `https` and `ssh`. Recommendation: keep; it is
  not the threat this plan addresses and some users have internal plain-http remotes.
- **e7. Projects that are not sandboxed, and the repository-local settings honest users lose** (second critic, M7). Every
  repository the app runs git in loses its repository-local `core.sshCommand`, `credential.helper` and signing settings to the
  user's global ones (3.6.6): a user with a second account configured in one repository pushes from Nucleic with the wrong key, and
  a user who signs commits in one repository gets unsigned commits from Nucleic. For a project no container has ever written, that
  buys nothing: its agent runs on the host and could change those files directly. Options:
  - **a. Harden every repository as planned** (3.6.6 applies everywhere). Cost: those users must move the settings into a global
    `includeIf "gitdir:…"` section or push from a terminal.
  - **b. Keep them for projects that have never been sandboxed** (+0.5 day). The test is `project.sandbox == nil` and the project is
    not Nucleic Control. A container is only ever created for a project whose `effectiveSandbox` is non-nil, which needs a stored
    `sandbox` with `enabled` (or a Control project); the settings sheet stores a `sandbox` on every save, and nothing in the tree
    sets it back to `nil`, so `sandbox == nil` means no container has ever mounted the repository (a user who once saved the
    settings sheet without a sandbox loses the exemption; that errs safe). Such projects **get** every other part of H3: the fixed
    pins (fsmonitor, hooks off, diff programs, `core.worktree`, submodule children), the location rule, PATH, transports, K0. They
    **keep** their repository-local `core.sshCommand` (no `GIT_SSH_COMMAND` from the snapshot unless Managed Git or the inherited
    environment sets one), their `credential.helper` entries (no row c1 reset; Managed Git's caller entries are still re-emitted
    after them), and their signing keys and programs (rows d1 and d2 omitted). Switching the sandbox on stores a `sandbox` and ends
    the exemption for good, even if it is switched off later. The build: `HostGitTrustSnapshot` gains the set of exempt common
    directories and `HostGitSpawnRequest` a `keepsRepositoryPrograms` flag, set by the runner, read by `prepare`; one test per kept
    setting and one that the exemption ends when a sandbox is stored.
  Recommendation: **b**, if the owner accepts that a sandbox switched on later drops the settings for good; otherwise **a**.

**(f) Stage app commits through a checked copy of the index (part K0, 2.0 days, landing 1)?** *Answered 2026-11-16: a, yes, in
landing 1.* (Second critic, M4; section 3.14.)
An index entry whose name climbs out of the work tree makes the app's own `add -A` copy any file the user can read into objects the
agent can read; the commit records it and autoship pushes it to a remote the agent chose, with no user action and no program run.

| Option | Cost | Leaves exposed |
|---|---|---|
| a. Yes, in landing 1 (what this plan builds) | 2.0 engineer-days (23.0 includes it); 50 to 100 ms per ship and per nvrsion edit on a 100,000-file repository (U, drill O12); repositories with a split index cannot ship from Nucleic until it is turned off | nothing for chain 22 |
| b. Defer it to a later slice | landing 1 is 2.75 smaller (K0 2.0, part H's staging 0.25, review 0.5): 20.25, or 26.0 with option R | chain 22 until K0 is built: no later stage closes it otherwise, because G3 leaves the index writable |

Recommendation: **a**. It is race-free, needs nothing from H2 or landing 2, and closes a no-user-action exfiltration that the agent
can aim at `~/.ssh`.

**(g) Strict mode for a git newer than the ceiling: keep it?** *Answered 2026-11-16: c, strict for hook-firing calls only.* (Second critic, S5; H3-D7 was a supervisor decision.) In landing 2,
a repository whose config has any section git does not define (`gitflow`, `git-town`, `hub`, `github`, an editor's section) is refused
while the running git is newer than the ceiling. Who is hit: every user whose app-runner git is Homebrew's (or whose SDK runner's git
is, for snapshots and convergence; 3.9.7), within about twelve weeks of each git release, in every such repository, until an app
release raises the ceiling; turn-end counts, ship and new chats stop there with M1.

| Option | Cost | Leaves exposed |
|---|---|---|
| a. Strict, as planned | the outage above, once per git release, for Homebrew users with third-party sections | nothing new: a new program-running key in a new git release is refused |
| b. Not strict: allow third-party sections at any version, refuse only unknown keys in git's own sections | none | a section that a newer git starts to read and that names a program runs until the ceiling is raised (`hook.*` in 2.54 is the one case this plan found; how often it recurs is not known) |
| c. Strict only for hook-firing calls; reads allowed | as a, but turn-end counts keep working | as b for reads |

Recommendation: **c**: it keeps the visible counts working for Homebrew users while keeping the fail-closed rule for the calls
that can run hooks and drivers.

### 8.3 The questions after step 0 and the third review (answered 2026-11-16; kept for the record)

Two questions were put: **h** (after step 0; rewritten after the third review with its sizes and complete lists) and **i** (new,
from the third review's items). **Both were answered on 2026-11-16, each at option a, the recommended option, with the sizes below in
front of the owner (8.1). Nothing is open; landing 1 may be dispatched: step 0b first, then the freeze, then the waves of 5.9.** The
text below is kept as put; where it says "recommended" or "open", this paragraph governs.

**(h) Landing 1 does not close what you were told it closes on a newer git. Do we grow landing 1 so that it does, on every git?**
**ANSWERED 2026-11-16: option a.**

*What changed.* Before any part was written, step 0 tested git 2.39.5 to 2.56.1 and git's development branch. It found that on git
2.55 and later an agent can defeat the switch landing 1 relies on to turn off hooks defined in a repository's settings, by adding one
more setting, and that the "read-only" git commands the app runs at every turn end write the git index and so fire one of those
hooks. git has no other off switch. So on any git of 2.54 or later, which is Homebrew's git, Git for Windows, current Linux
distributions, and possibly Apple's own git on macOS 27 (this could not be checked here; drill O0 records it), landing 1 as decided
would let an agent's hook run on your Mac as you, with no action from you, at every turn end, nvrsion edit, snapshot, autoship and
new chat; on 2.54.x it would instead stop all of those. What you were told ("landing 1 closes the no-user-action chains; hooks never
run") is true only on a git older than 2.54. Two reviewers then tested option a on real gits and found it sound, with items to fix
in place; their fixes are priced below. They also found two holes that exist in today's app under every option (a host `git worktree
prune` that follows a link and deletes folders of yours; a host `git worktree repair` that writes a git pointer into a folder of
yours, after which your own git there runs an agent's program). Closing those costs about 1.75 engineer-days under any option and is
included in every row.

| Option | Cost | Before H2 | What stays exposed | What honest users lose, and what they see |
|---|---|---|---|---|
| **a. Run every app git call with a private copy of the repository's git settings that the app writes itself (the app-owned profile, 3.12), in landing 1. Landing 2 shrinks to the quarantine gate.** | landing 1 29.5 → **47.0** engineer-days (41.5 before the reviewers' items); landing 2 10.0 → 1.0; H3 39.5 → **48.0** | about **18.5** working days instead of 12; H2 starts about 6.5 working days later | on every git: no repository-named program runs for any app git call, with no check-then-run race. Left: the ref redirection and the folder swaps during a call (data, and for the work tree confidentiality; detected and quarantined for the app's own calls, not detected for snapshots; later stages G3 and G5); one submodule case, which question i decides; the pre-land hook (by design, labelled); your own git tools (F3) | **Repositories with their own filter** (git-crypt, nbstripout installed into the repository): change counts keep running on the raw files, so a covered file can show as changed; every commit, ship, autoship and nvrsion edit that touches a changed covered file, a snapshot while one is changed, and every new chat (it checks out the covered files) stop with banner M12 "Nucleic didn't commit or save …", until H3-1 or until you define the filter in your global git config. **Their own merge drivers and `branch.<b>.mergeOptions`**: those merges conflict instead. **A per-repository proxy, CA file or extra header** (`http.*`): fetch and push use your global ones; in a partial clone with such a setting, or whose remote is a folder on this Mac, merges and checkouts are refused before they start (M13). **A Git LFS server that is a folder on this Mac**: no push (M6's variant). **An ignore or attributes file the repository names in another sandboxed folder**: no commits there (M11b), counts continue. **A link inside the `.git` folder** (for example objects moved to another disk and linked): every app git call refused (M3's link variant) until the link is replaced by the real folder. **A repository using `extensions.submodulePathConfig`** or an extension newer than git 2.56: every app git call refused (M11). Settings reached only through an include, or not on the app's list: git's default, which can change how a merge or commit is written but not what is staged. New worktrees get absolute pointers where `worktree.useRelativePaths` asked for relative ones; repository lock timeouts above 5 seconds are capped. Nothing is refused because of the git version, and nothing because of an unknown settings section |
| b. Landing 1 as sized, plus a version policy: prefer a git older than 2.54 (Apple's, when it is older), and refuse everything that can fire a hook or write the index on 2.54 or later; build option a later in place of landing 2 | landing 1 **35.25**; then about **13.75** for option a and the gate (option a's 47.0 less the 34.25 that landing 1 already holds, plus part N's 1.0); H3 about **49.0** | about 14 working days | until option a lands (after H2), on a git older than 2.54: repository filters, merge drivers and `lfs.extension.*` programs on the automatic writes (nvrsion edits, snapshots, autoship; chains 3, 4, 6, 20), merge drivers in launch recovery (24), files the repository names for the network (cookie, client key, CA; 14), and the submodule case of question i for `commit` and `stash`. On 2.54 or later nothing runs, because those calls are refused. Then as option a | **everyone whose only git is 2.54 or later gets a read-only app** until option a lands (no commits, ship, autoship, push, new chats, snapshots, restores, transfers, materialisation, the phone's full diff; counts still update), with banner M7: every Windows user, Linux users on current distributions, and every Mac user if Apple's git for macOS 27 is 2.54 or later; users with both gits run Apple's older one, and a repository using reftable or another newer git feature is refused by that git itself. Until then, sandboxed projects lose their repository-local ssh key, credential helper and signing (e7 keeps them for projects never sandboxed); filters keep working on an older git. From landing 1, as under a: a link inside the `.git` folder (for example objects moved to another disk and linked) stops every app git call (M3's link variant) until it is replaced by the real folder. After option a lands: everything in option a's row |
| c. Landing 1 as sized, nothing more; landing 2 as planned | landing 1 **34.25**; landing 2 10.0; H3 **44.25** | about 13.5 working days | on a git of 2.54 or later: configured hooks at every turn end, nvrsion edit, snapshot, autoship and new chat (chains 3, 4, 5, 6, 12, 25, R1, R2), with no action from you, until landing 2 (after H2); on every git: repository filters, merge drivers and `lfs.extension.*` on the automatic writes, merge drivers in launch recovery, the network files of chain 14, and the submodule case of question i, until landing 2; after landing 2 all of these **racily**: one background process in a container can win once, which is arbitrary code on your Mac | as decided: repository hooks; repository-local ssh key, credential helper and signing for sandboxed projects (e7 aside). From landing 1, as under a: a link inside the `.git` folder (for example objects moved to another disk and linked) stops every app git call (M3's link variant) until it is replaced by the real folder. After landing 2: repositories with their own filters or merge drivers cannot ship (M1, e2), and in strict mode (g) a repository with a third-party settings section stops writing for Homebrew users after each git release until an app update |

**What the revision supersedes, stated again.** Under option a, owner answer e3 (refuse hook-firing calls on git 2.54.x) and answer g
(strict mode) are superseded **only in the less disruptive direction**: nothing is refused by version and no settings section is
refused, while hooks stay off on every version. Under options b and c, e3 and g **stand as answered**. Answer e2 stands under every
option.

**Recommendation: a.** It is the only option that makes landing 1 do what you were told on every git the app can meet, and it costs
H3 about 3.75 engineer-days more than option c with the fixes every option needs (48.0 against 44.25), because most of landing 2 is
then not needed. The price is about 6.5 working days before H2 against the first plan (about 5 against option c) and the honest
losses in its row. Option b is cheaper before H2 but makes the app read-only for anyone without an older git, depends on Apple's git
version, which this plan cannot establish, and costs the most in total. Option c leaves the hole open with no user action needed.

**(i) A submodule's own settings, through the app's `stash` (new, from the third review).** **ANSWERED 2026-11-16: option a.** *What it is.* When Nucleic merges a chat
into the project folder (ship, and autoship) and the folder has uncommitted changes, it first sets them aside with `git stash push`.
In a repository with a submodule, git then runs a second git inside the submodule, and that one reads the submodule's own settings,
which an agent can write; one setting in the repository's `.gitmodules` file makes git do that check, and the app cannot switch it
off race-free, because git reads the file at the moment it runs. So an agent can make a program of its choice run on your Mac at the
next autoship merge into a dirty project folder (V on git 2.39.5 and 2.56.1, through the private settings copy too). The same trigger
through `commit` is closed in landing 1 at no cost: the app never runs `commit` when nothing is staged. Only `stash` remains.

| Option | Cost | What stays exposed | What honest users lose, and what they see |
|---|---|---|---|
| **a. Refuse the app's `stash push` in a repository whose git index holds a submodule** (decided from the index the app already checks, race-free) | about 0.1 engineer-day, inside landing 1's sizes | nothing for this case | in a repository with a submodule, a ship or autoship merge into a project folder that has uncommitted changes stops with banner M14 ("Nucleic didn't merge … Commit or set those changes aside from your terminal"); with a clean project folder, nothing changes |
| b. Leave it open | none | an agent's program can run on your Mac at an autoship merge into a dirty project folder of a repository with a submodule, with no action from you (autoship is off by default and Control-only) | nothing |

**Recommendation: a.** It closes the last no-user-action program run that option a of question h leaves, it is race-free, and its
cost falls only on merges into a dirty folder of a repository with a submodule, where the user can commit or set the changes aside
first.

### 8.4 For the owner after step 0b (all answered or shown 2026-11-16; kept for the record)

Step 0b (2026-11-16) touched three things the owner was told when answering questions h and i. **None of the owner's answers changes,
and none is reopened**; each point says what was told and what step 0b found. Points (2) and (3) are questions, each with the
recommended option; **the owner answered both on 2026-11-16, each at the recommended option (a), with the correction of point (1) and
the sizes 53.1 and 54.1 in front of him; the plan was written for those options and is unchanged by the answers.** Point (1) is a
correction for the record and needs no answer (check of step 0b's revision): its fix is a technical choice with no honest loss,
decided by the supervisor (H3-D89), which the owner may overturn like any supervisor decision. **It was shown to the owner on
2026-11-16, in the question that put (2) and (3).**

**(1) Question i said the `commit` form of chain 23 was "closed in landing 1 at no cost: the app never runs `commit` when nothing is
staged". That was not true for nvrsion's per-edit commit.** The commit names its paths (`--pathspec-from-file`), and the
nothing-staged check covered only a commit with no paths; with nothing to commit it ran a submodule's own filter, a program an agent
can name, at an agent edit with no user action (V, git 2.39.5 and 2.56.1, through the private settings copy). Answer i (refuse
`stash push` with a submodule) is untouched and still needed for the `stash` form. The fix is in the runner: every app commit gets
`--allow-empty` after a check that found something to commit, so git never takes the path that starts the second git (3.12.4,
H3-D89); a race lost against the agent makes an empty commit, never a program run. Cost about 0.25 engineer-day, inside 5.7's new
sizes. **No answer is needed:** the fix closes the hole race-free with no honest loss, and an empty commit can only come from the
agent's own race. The alternative the supervisor considered and did not take, refusing nvrsion's per-edit commit in a repository
whose index holds a submodule as answer i does for `stash`, would stop nvrsion there for no gain in safety.

**(2) Removing a chat's worktree: whether git or the app checks that it is clean.** *Answered 2026-11-16: option a, "App checks, then
force"; confirms H3-D90.* The owner was told nothing about this case. Step 0b
showed that `git worktree remove` without `--force` starts a second git that checks the folder, and that a submodule populated during
that one call would run its own filter (a race inside one call; S, not probed), while in the private settings copy the check reads the
settings of the worktree that runs the command, not the one being removed (V). The plan as written has the app check the folder
itself (its existing clean check, run in that worktree's own settings) and then remove it with `--force`, which starts no second git
(3.12.4, H3-D90). What honest users see: the check ignores edits inside a submodule's folder, as the owner's answer c already decided
for the change counts, so a chat worktree whose only changes are inside a submodule is removed with those edits, where git without
`--force` refused. The app's automatic reclaim already forced removals on this same check after git refused, so for it nothing
changes. *Options:* **a. the app checks, then `--force` (recommended; what the plan builds)**; b. keep git's own check, run in the
settings of the worktree being removed (+0.25 engineer-day in R2, −0.25 in R7), which keeps git's refusal for submodule edits and leaves
the race inside one call open. **Recommended: a**: it removes the last place where app git can start a second git in a submodule, at
the cost of submodule edits in a chat worktree the user asked to remove (or that reclaim already removes today).

**(3) The size.** *Answered 2026-11-16: option a, "Proceed as revised": landing 1 at 53.10 engineer-days, H3 54.10. The text below
gives the figures before the supervisor's decisions H3-D98 to H3-D101 (52.75 and 53.75); the figures put to the owner were 53.10 and
54.10 (5.7).* The owner answered question h with landing 1 at 47.0 engineer-days and H3 at 48.0. After step 0b they are **52.75**
and **53.75** (+5.75; 5.7), and H2 starts about three working days later than at that answer (about nine later than first planned).
About 1.0 of the growth would be needed under every option of question h (the commit fix of point 1 and four places where the app or
the SDK removes or writes a git admin folder by a path an agent can redirect, 3.12.4); the rest is the private settings copy made
exact (one copy per worktree, keys with no value, bare repositories, the complete key lists). Answer h stands: option a remains the only
option that keeps the promise on every git, and the growth does not change the comparison of 5.8 (options b and c would carry the
same 1.0). *Options:* **a. proceed with landing 1 as revised (recommended)**; b. ask for a re-priced question h. **Recommended: a.**

## 9. Supervisor decisions

Each is a decision the owner may overturn. The critic's eight must-change items (M1 to M8) and its should-change list (S1 to S9)
were accepted on 2026-11-16; where each landed is noted. In H3-D1 to H3-D30, "M" and "S" numbers are the first critic's. The second
critic's seven must-change and eight should-change items were accepted on 2026-11-16 too; H3-D31 onward record them, and there
"M" and "S" are the second critic's. A decision marked SUPERSEDED stays for the record. The owner's answers of 2026-11-16
(8.1) are marked on each decision they touch: CONFIRMED BY THE OWNER, or REPLACED BY THE OWNER'S ANSWER; H3-D48 onward record what
the answers forced.

- **H3-D1.** Two copies of the rule: the app's internal, the SDK's `package`, kept identical by a behavioural parity test with a
  fake `git`; a shared `public` type or seam is only PROPOSED (4.2). Reason: separate packages, a mirrored SDK, no new `public`
  without the owner.
- **H3-D2.** Pins go on the command line (`-c`), never in `GIT_CONFIG_COUNT`, after the credential splice has decided and ahead of
  its flags; the caller's own `GIT_CONFIG_COUNT` entries for pinned or reset keys are re-emitted as `-c` after the pins (M4, rows c
  and e). Reason: the splice treats `GIT_CONFIG_COUNT` as "already provisioned", the command line is read last, and Managed Git's
  token and signing settings must survive.
- **H3-D3.** System and global config stay in effect in the normal profile; their program keys are re-pinned from a per-repository
  snapshot that drops anything from a file inside an agent-writable root (S6). Reason: they are the user's; disabling them would
  break keychain helpers, 1Password signing and global LFS. Narrowed by step 0's revision: in the profile, system and global config
  are replaced by `S/global` (their data keys and driver definitions) and the program keys still arrive as pins; they stay in
  effect only for inert queries (3.6.1).
- **H3-D4.** No `GIT_ATTR_SOURCE`, `--attr-source` or `GIT_ATTR_NOSYSTEM`. Reason: Apple's 2.39 lacks the first two, they do not
  cover `info/attributes`, and undefined or refused drivers make attributes inert.
- **H3-D5.** Classification by verb inside the runner, with a closed read list and unknown verbs hook-firing; transports
  `https:ssh:http`; `file` only for a bundle source, the one "Convert to control" clone (M7), and `DEBUG` test seams (S8). Reason:
  protected by default, no call-site edits for classification. (The test seams' process-wide form is SUPERSEDED by H3-D40; `merge-tree`
  leaves the read list by H3-D43.) The transports are CONFIRMED BY THE OWNER (answers e1 and e6, 2026-11-16).
- **H3-D6.** Landing 2's check runs for every call that has a location, in the app runner, with no cache, and compares stamps after
  the call (M1). Reason: the smallest window and tamper evidence; a few small reads per call. Not built under the recommended answer
  to question h (H3-D57).
- **H3-D7.** Sections git does not define are allowed while the running git is at or below the ceiling (2.56.x) and refused above
  it; unknown keys in git's own sections are always refused (M1). Reason: git never reads third-party sections today, and a newer
  git's new program-running section must fail closed. SUPERSEDED as a supervisor decision (H3-D45), then REPLACED BY THE OWNER'S
  ANSWER g (option c, 2026-11-16): strict for hook-firing calls only, reads allowed above the ceiling (H3-D50).
- **H3-D8.** No scan of the hooks directory; attributes are read only for driver names to pin empty (3.9.4). Reason: hooks are always
  pinned off; refusing on attributes would refuse every repository with LFS or `text` settings.
- **H3-D9.** The app runs `git-lfs push` itself, by absolute path, before every app push in an LFS repository, and refuses the push
  when git-lfs is missing, decided without running git (M5). Reason: one place for four push sites; no pointer-only pushes; never
  `git lfs`.
- **H3-D10.** `core.hooksPath=/dev/null` on POSIX (verified), an app-owned empty directory on Windows. Reason: no state on POSIX;
  `NUL` on Git for Windows is unverified.
- **H3-D11.** Hydrangea's automatic paths are gated in the app's data sources, not in the SDK. Reason: no SDK API change; the data
  sources already decide what the SDK works on.
- **H3-D12.** Sandboxed projects whose folder is a linked worktree or a submodule checkout are refused host git (M8); CONFIRMED BY
  THE OWNER (answer e4, 2026-11-16). Reason: there is no recorded common directory the app can trust for them. Extended by H3-D32 to a sandboxed project
  folder that lies inside another repository.
- **H3-D13.** The SDK applies the pointer rule in its structural form, without the recorded set (3.5.3). Reason: the SDK cannot see
  the app's records without a new `public` seam, and a forged admin directory inside another repository requires write access the
  agent would not gain from. This is the one place where item 6 of the supervisor's decisions is applied in a weaker form.
- **H3-D14.** The recorded project root for the scratch check is `run.vmShareRoots.first`, pinned by a test. Reason: no new field on
  the SDK's public `RunSpec`, and no edit to the run-spec sites.
- **H3-D15.** The SDK's convergence `commit-tree` calls pass `--no-gpg-sign`. Reason: the SDK has no user-program snapshot, and its
  internal marker commits must not depend on signing settings an agent can write.
- **H3-D16.** The git version is learned per executable identity (realpath, device, inode, size, modification time) by
  `git version` in an empty app-owned directory, re-probed when the file changes; 2.54.x refuses hook-firing calls; 2.55 and later
  get `hook.<event>.enabled=false` for every githooks(5) event at v2.56.0 (M1). The refusal on 2.54.x is CONFIRMED BY THE OWNER
  (answer e3, 2026-11-16). Reason: race-free where git allows it (S: the event
  switch exists from v2.55.0, not only on `master` as the critic read), and an explicit refusal where it does not. Extended by
  H3-D38: an unknown version is refused like 2.54.x, and Apple's shim is resolved to the real git. Its refusals and its claim that
  the event pin closes configured hooks on 2.55 and later are SUPERSEDED by H3-D54 (step 0: the decoy).
- **H3-D17.** `gc.auto=0` and `maintenance.auto=false` on every app git call. Reason: no automatic maintenance driven by
  agent-written config; the user's own git still maintains the repository.
- **H3-D18.** URL-like subsections in key names are redacted; values are never shown or logged. Reason: credentials in URLs.
- **H3-D19.** Notices go through the existing error banner. Reason: no new UI in a stopgap; the banner already deep-links.
- **H3-D20.** Agent-writable roots come from the app's records: the control base, the sessions root, and the root and worktree base
  of every sandboxed project. Reason: the file system's contents cannot tell the app what a container can write.
- **H3-D21.** Each runner keeps its current source of PATH (so neither changes which git a user gets) but keeps only absolute
  entries outside every agent-writable root, and spawns the resolved absolute path (S1). Reason: relative PATH entries resolve
  against the worktree; changing which git runs is a separate decision (open point 10.2).
- **H3-D22.** Credential helpers keep today's order: the user's system and global helpers, then the caller's (`GIT_CONFIG_COUNT`)
  helpers. Reason: probed (V) that this is git's order today; the critic's edit listed the caller's first while saying "today's
  order is kept", and today's order is what H3 must not change.
- **H3-D23.** The ref redirection through a `commondir` file swapped after the check, and a rename-and-link of the directory `C` or
  `T` in the window, are accepted as residual risks for H3: data only, detected after the call, closed by G3 (3.5.4). Reason: git's
  ref store ignores `GIT_COMMON_DIR` (V, S), so no environment variable can close it. Extended by H3-D34: the same swap of the work
  tree `W` is a residual risk too, and it is confidentiality, not data only.
- **H3-D24.** nvrsion trailers go in the message body; no automatic call passes `--trailer`. Reason: trailer alias names are the
  agent's choice.
- **H3-D25.** Empty alias pins for `lfs`, `remote-http`, `remote-https` and each bare-named credential helper (row a14). Reason:
  git falls back to a repository alias when a non-built-in's program is missing (V); an empty alias fails instead (V); race-free.
- **H3-D26.** Landing 2 refuses `hook.*` for hook-firing calls only, not for reads. Reason: reads fire no hook, and refusing them
  would stop turn-end counts for no gain. SUPERSEDED by H3-D55 and H3-D57: step 0 showed a read fires `post-index-change`.
- **H3-D27.** A scratch-container root nested inside another agent-writable root is refused (3.8 step 4). Reason: some other
  container could rename it between the check and the share; refusing is the only race-free answer.
- **H3-D28.** One writer of `AppStore.swift` in landing 1 (part J), none in landing 2. Reason: the file is 34,000 lines and edited
  by many plans. Extended by H3-D53: J works last in landing 1.
- **H3-D29.** The pins and flags apply to every call of every class, explicit actions included. Reason: protection by default; the
  follow-up H3-1 relaxes explicit actions only by pinning approved values. CONFIRMED BY THE OWNER (answer a, 2026-11-16: never in
  H3, then H3-1 after landing 2).
- **H3-D30.** The landings were re-cut: landing 1 holds everything that closes a chain without a check-then-run window (the mount
  finding, explicit work tree and git directory with the pointer rule, hooks off, the fixed-name pins with M2, M4 and S1 to S3, the
  diff flags, the transport allow-list with its one exception, the trailer move, git-lfs by absolute path); landing 2 holds the
  closed-list check with M1, M3 and M5's scan parts, S4 to S6, the empty pins of M8, and the Hydrangea gate. Reason: the
  supervisor's instruction; landing 1 ships before H2. The cut stands; "landing 1 ships before H2" was SUPERSEDED pending owner
  question 0 (H3-D46) and is CONFIRMED BY THE OWNER (answer 0, option 1, 2026-11-16), with option R's parts in landing 1.

The second critic's items (2026-11-16):

- **H3-D31. Child git in a submodule** (M1). Fixed pins a15 `diff.submodule=short`, a16 `status.submoduleSummary=false` and a17
  `diff.ignoreSubmodules=dirty`; `--ignore-submodules=dirty` also for `diff-index` and `diff-files`; `--no-recurse-submodules` for
  `fetch`, `pull` and `push`. Section 2's row R1 is closed by landing 1 only with a15. The survey of every place git starts a child
  in a submodule is the table in 3.6.1; it found chain 23 (`commit` with nothing to commit; the per-name override beats a17), which
  stays open in landing 1 and is narrowed racily by landing 2's per-name pins. Reason: pins are race-free where git lets them win;
  where a per-name key beats the pin, only a name-aware check can follow, and that is landing 2's kind of check. The flag's
  consequence for submodule edits is CONFIRMED BY THE OWNER (answer c, 2026-11-16).
- **H3-D32. The link-free walk** (M2). Below an agent-writable root no path component may be a link; links above every root are
  followed; the walk for `.git` stops at the outermost agent-writable root, and a `.git` above it refuses `unsupportedLayout`; the
  trust snapshot resolves project paths the same way and leaves out a project whose path has a link below a root. Reason: a link
  planted before the check otherwise sends every automatic call, writes included, into another repository of the user's.
- **H3-D33. The SDK's form of the walk** refuses a link at the work tree and between it and `cwd`, and follows links above the work
  tree. Reason: the critic's `realpath(cwd) == cwd` rule would refuse every SDK call through `/var` on macOS, where the hydrangea
  test suites' temporary directories are; the residual is declared in 4.3.
- **H3-D34. The work-tree swap after the check** (M3) is detected (the after-call check compares `W`'s identity; parts H and K0
  compare it between `add` and `commit` and skip the commit) and stated as confidentiality; it is closed by the new stage G5, a
  descriptor-based working directory. Reason: the objects are written before any check can see the swap; only a spawn that does not
  use the path can prevent it, and that needs the runners' own spawn path.
- **H3-D35. Part K0 in landing 1** (M4), 2.0 days, covering ship, autoship, `NvrsionTrunk.recover` and `NvrsionTrunk.land` (whose
  pathspec matches by prefix, so the critic's "safe" did not hold). Reason: it closes a no-user-action copy of any readable file to a
  remote without a race and depends on nothing later; no later stage closes it otherwise. CONFIRMED BY THE OWNER (answer f,
  2026-11-16).
- **H3-D36. The pending scope** (M6): `HostGitTrust.$pending` around `initRepo` in `createProject` (named `addProject` in earlier
  revisions; the 2026-11-16 re-read found the call there), `detectDefaultBranch` in
  `addClonedProject` (a fourth flow the critic did not list), and `adoptUpstreamRemote` and `detectDefaultBranch` in
  `runCloneIntoControl`; not around the clones, which need no location. Reason: the folders are new names the app just chose, no
  container exists for them yet, and the scope trusts exactly one root for seconds.
- **H3-D37. A read-class call with no repository inside an agent-writable root returns status 128 without spawning** (M6), so the
  first session in a sandboxed folder still initialises it; its `git init` and seed commit then run against the already recorded
  `<root>/.git`, so it needs no pending scope. Reason: probes must keep their meaning, and nothing runs.
- **H3-D38. The git version fails closed** (S1): an unknown version refuses hook-firing calls (and is strict in landing 2); on
  macOS a resolved `/usr/bin/git` is replaced by `xcrun --find git`'s result, re-resolved when `/var/db/xcode_select_link` changes,
  with `DEVELOPER_DIR` in the key. Reason: the shim's own identity does not change when the git behind it does.
- **H3-D39. Option R keeps shallow repositories and the user's global data keys** (S2): `S/shallow` links to `<C>/shallow`, and the
  closed data-key list, extended with the keys that change read output, is copied from the user's system and global config into
  `S/global`; the list is one constant maintained with the ceiling. Reason: without them `aheadBehind` failed on shallow clones and
  global `core.autocrlf` changed counts (V). Option R is in landing 1 (owner answer b); extended by H3-D51.
- **H3-D40. Test seams are task-local or per instance** (S3): `HostGitSpawnPolicy.$testOverride` set by a `.localGitTransport`
  trait; the SDK's `HostGitHardening.$testLocalTransport` or the call's own `env`; `HostGitTrust` as a union of weakly held
  per-store snapshots with a task-local override. Reason: Swift Testing runs tests in parallel in one process. SUPERSEDES the
  process-wide seams of H3-D5.
- **H3-D41. A leading bare `git-lfs` in the user's LFS filter values is replaced by the absolute path** (S4). Reason: on a Finder
  launch the app runner's `PATH` is launchd's, so today git cannot start `git-lfs` and LFS repositories fail; drill O10 expects the
  fixed behaviour and records today's.
- **H3-D42. Landing 1 quarantines** (S6), in memory, until restart, fed by the after-call check and by K0; landing 2's stamps feed
  the same set. Reason: landing 1's detections otherwise have no consequence, and the work-tree swap copies files out. CONFIRMED BY
  THE OWNER (answer d, option a, 2026-11-16).
- **H3-D43. `merge-tree` is hook-firing and a merging call** (M5); a read verb with `--textconv`, `--filters` or `--ext-diff` is
  hook-firing; the read class's sentence says clean filters still run. Reason: `merge-tree` runs merge drivers (V).
- **H3-D44. The never-sandboxed test for owner question e7 is `project.sandbox == nil` and not Nucleic Control** (M7), +0.5 day.
  Reason: a container is only created for a stored, enabled sandbox or a Control project, and nothing sets `sandbox` back to `nil`,
  so the test errs safe without a new field or a migration. CONFIRMED BY THE OWNER (answer e7, option b, 2026-11-16); built in
  landing 1 as H3-D49 specifies.
- **H3-D45. Strict mode goes to the owner** (S5) as question 8.2.g; the Hydrangea gate decides strict mode with the SDK runner's own
  git (`verdict(forWorkTree:verbClass:executable:)`). The owner answered c (H3-D50); the gate part stands. Reason: its cost falls on every Homebrew user after each git release, which is
  a product choice; and the gate must judge the git that will run.
- **H3-D46. The order of work goes back to the owner** as question 0, recommended option 1 (landing 1 with option R before H2),
  with option 3's smaller first cut defined from the parts. Reason: the owner's decision rested on "a few days" and "17 to 18
  engineer-days"; landing 1 was 23.0 (28.75 with option R) and H3 38.75. Answered: option 1 (2026-11-16); option 3's cut is not
  built.
- **H3-D47. Section 2's chains 22 to 24 and stage G5 are added**, and every size is recomputed from the parts in 5.7. Reason: each
  new finding needs a row that says what closes it, and every repetition of a number must agree with the parts.

The owner's answers (2026-11-16):

- **H3-D48. The answers are recorded and the plan is definite for landing 1** (8.1). Landing 1 is step 0, parts A to K0, option R's
  parts R1 to R5, the e7 exemption and part P: 29.5 engineer-days (5.7). Every passage that was conditional on an answer now states
  the decided case; section 8.2 keeps the questions as put. Reason: the owner answered every question at the recommended option.
- **H3-D49. The e7 exemption, exactly** (3.6.6, 4.1). `HostGitTrustSnapshot.exemptCommonDirectories` holds a recorded common
  directory only when every project recorded with it has `sandbox == nil`, is not Nucleic Control, and has its bounded-canonical root
  outside every agent-writable root; the app runner sets `HostGitSpawnRequest.keepsRepositoryPrograms` from it; `prepare` then omits
  rows c1, c2, d1 and d2, sets `GIT_SSH_COMMAND` only from the caller or the inherited environment, keeps the inherited `GIT_SSH`, and
  re-emits in row e only keys still pinned. The SDK has no exemption. A's and C's writers each carry 0.25 of its 0.5; D's share is one
  line. Reason: the question's text named the set, the flag and the rows; the nesting and shared-root conditions keep the exemption
  to repositories no container can write, and omitting c2 with c1 keeps git's own helper order instead of asking the user's helpers
  twice.
- **H3-D50. Strict mode as answered** (owner answer g, option c; 3.9.3): `strict = (executable.isAboveCeiling || executable.version
  == nil) && verbClass != .read`; the Hydrangea gate judges SDK work as hook-firing and so stays strict above the ceiling. Part K's
  size is unchanged. Reason: the answer's words, applied to the one place landing 2 computes strictness.
- **H3-D51. Part R5's push reads its remote and its objects through `S`**: R1 copies the remotes' URL keys (`remoteDataKeys`) into
  `S/config` as data and links `S/lfs` to `<C>/lfs`; R5 adds only an `extension HostGitLFS` with the frozen overload of 4.1. 0.25
  moves from R5 to R1; option R stays 5.75. Reason: the plan had R5 write into `S/config`, which only R1's file builds, so two parts
  would have owned one file's behaviour; and git-lfs looks for the objects it pushes under the common directory, which for the push
  step is `S` (git-lfs's documentation, D; drill O10 confirms). The URL keys are data and are inert for the read verbs.
- **H3-D52. Part P labels nvrsion's pre-land hook in landing 1** (owner answer e5): one sentence in `ProjectSettingsSheet`'s caption,
  0.25 day, which raises landing 1 from 29.25 to 29.5. Reason: the answer says "labelled now", and no part carried the label.
- **H3-D53. The build order of landing 1** (5.9): edit-only writers in five waves, at most five at once; declarations first, with
  placeholder bodies, so that a dependent part can start; one integration worker compiles on the Mac after wave 1 and before wave 5,
  and rolling in between; `AppStore.swift`'s one writer, part J, last; `LocalGitTransportTrait` frozen in 4.1 because other parts'
  `@Suite` lines name it; test helpers private. Reason: the supervisor's dispatch rules, applied to the parts' dependencies.
  Extended by H3-D65 (new parts and waves).

Step 0's facts (2026-11-16). The supervisor accepted all six of step 0's contradictions as facts; these decisions apply them. Where
one depends on the owner's answer to question h, it says so; each holds for option a, which the owner chose on 2026-11-16 (the
alternatives are not built).

- **H3-D54. No call is refused or treated differently because of the git version** (3.4). Under the profile, no git version reads a
  hook definition from a file the profile names, so the 2.54.x and unknown-version refusals and message M7 are withdrawn, pin row b
  stays as a second line only, and per-name pins (design (iii)) are not built. SUPERSEDES the refusal parts of H3-D16 and H3-D38 (the
  version probe, the Apple shim and the identity keying stand) and, in effect, owner answer e3, as the owner confirmed in answering question h (option a, 2026-11-16). Reason: step 0
  showed the event pin can be defeated by a decoy key and that 2.54.x refusal stops the SDK's 75 calls; a profile that reads no
  repository config makes the version irrelevant to hooks.
- **H3-D55. Classes decide where a call runs, not whether it is safe** (3.3): inert queries (`rev-parse` (narrowed by H3-D73), `config`, `worktree list`,
  `remote` read forms, `version`) in the plain location; no-location calls with the app-owned global file; everything else in the
  profile. SUPERSEDES H3-D5's read list as a safety boundary (its transports stand) and H3-D26. Reason: step 0's item 2 showed a "read"
  writes the index and fires a hook; the profile makes both harmless; and the inert queries must answer with the real paths
  (V: `rev-parse --git-common-dir` and `worktree list` report `S` in the profile).
- **H3-D56. The profile never falls back to the plain location**; when `S` cannot be built or used the call is refused with M11.
  SUPERSEDES option R's fallback (3.12.2 as first written). Reason: after step 0 the plain location means a configured
  `post-index-change` hook at every turn end on git 2.54 and later.
- **H3-D57. Landing 2's config check is not built** (3.9, 5.5); landing 2 is part N only. In effect SUPERSEDES H3-D6, H3-D7 as
  replaced by H3-D50 (owner answer g), H3-D8 and H3-D45's strict-mode part, as the owner confirmed in answering question h (option a, 2026-11-16). Reason: with the profile, no call
  that can run a program reads repository config, so the check guards nothing and its race has nothing to race.
- **H3-D58. Executables other than git and gh are passed through unchanged** (3.1 step 2), decided by the resolved file name;
  fake-git shims with other names are pass-through too; `productRunnersAreGitOrGh` keeps production honest; `maxArguments` stays the
  git batching budget and the five boundary tests name their constants. Reason: step 0 found about 43 tests running other programs
  and six files of shims the hardened path would break, and production runs only `git` and `gh` through the runners.
- **H3-D59. The turn-end diffs stay porcelain `diff`**; they are not converted to `diff-files`/`diff-index`, and part K0 retries
  `index.lock` for up to two seconds. Reason: plumbing does not apply `diff.renames`, so the counts would change; in the profile the
  index write fires nothing, and the retry covers the moment a refresh holds the lock.
- **H3-D60. The pending scope covers materialisation's probe and safe-move's repair and verify** (3.2), and accepts the pending
  root's own linked worktrees. Reason: step 0 found both flows run git in a new folder inside an agent-writable root before the
  project is saved, and safe-move's verify enters the worktrees; the same argument as H3-D36 shows an agent gains nothing.
- **H3-D61. An exempt location (owner answer e7) gets its ssh, credential and signing keys through `S`** (3.6.6), in git's order.
  Reason: the profile reads no repository, system or global file, so "git reads them itself" no longer happens; the answer's effect
  is kept exactly.
- **H3-D62. The user's own filter and merge-driver definitions from system and global files outside every agent-writable root are
  carried into `S/global`.** Reason: honest output stays what the user's own git would produce; it is today's behaviour for those
  programs, already accepted as open point 10.11.
- **H3-D63. Every filter the repository's config defines is marked required with no command in `S/config`** (3.12.2), so git refuses
  instead of committing raw bytes (V). Reason: an undefined filter commits the work tree as it is, which in a git-crypt repository is
  the plaintext that autoship would push; refusing is the safe direction and owner answer e2 already accepts that such repositories
  cannot ship from the app until H3-1. Its "in `S/config`" is SUPERSEDED by H3-D75 (the markers go only to staging verbs).
- **H3-D64. The SDK builds its own profile under a root the app hands over through the existing `searchEnvironmentAugmenter`**, read
  only from the augmenter's output, with a temporary-directory fallback for the daemon and tests (3.12.7). No new `public`
  declaration. Reason: H3-D1's rule against new public SDK API; the augmenter is already public and already set by the app.
- **H3-D65. Parts and waves after step 0** (5.4, 5.7, 5.9): R3 is not built; R6 (app, wave 2) and R8 (SDK, wave 1) are new, both
  declarations first; R1, R2, R4, C, D, E, F, J and K0 grow as 5.7's table says; step 0b reads source before the freeze; the six test
  seams of 5.3 are assigned to D and E; `WorktreeManager.swift` and `NvrsionTrunk.swift` have one writer each again; `AppStore.swift`
  keeps part J as its only writer. Landing 1 41.5, landing 2 1.0, H3 42.5. Reason: the parts' dependencies and step 0's priced test
  survey. Its sizes are SUPERSEDED by H3-D84 (47.0, 1.0, 48.0); "`WorktreeManager.swift` has one writer" too (K0 and R7).
- **H3-D66. K0 parses an index in two passes and finds `link` before it checks entries** (3.14). Reason: step 0 showed a split index's
  replacement records fail the entry checks first, so the split-index refusal would never be reported as such.
- **H3-D67. The change is put to the owner as question h**, with the profile (a) recommended; CONFIRMED BY THE OWNER (option a, 2026-11-16). Reason: it changes what the owner was
  told landing 1 closes, its size and the start of H2, and it changes what honest users lose; those are product choices. Its sizes
  and lists are rewritten by H3-D84.

The third review (2026-11-16). Two critics reviewed the profile on real gits; the supervisor accepted every must-change and
should-change item of both. Where the two reports gave different text for the same item, the later report's (the second critic's)
was taken unless the earlier one was more specific; each decision says which. "M" and "S" below are the first critic's numbers;
"item" numbers are the second critic's must-change items.

- **H3-D68. Where each item landed.** First critic: M1 → H3-D69; M2 → H3-D70; M3 → H3-D71; M4 → H3-D72; M5 → H3-D76; M6 → H3-D78;
  S1 → H3-D82; S2 → H3-D80; S3 → H3-D79; S4 → H3-D72; S5 → H3-D81; S6 → H3-D80; S7 → H3-D77; S8 → R4 (5.4); S9 → H3-D84; its
  groundwork's preconditions (identity carried, guarded verbs, partial clones, `GIT_OBJECT_DIRECTORY`, the key-by-key pass) → 3.12.5,
  H3-D73, H3-D79, H3-D80. Second critic: items 1 to 4 (= M1 to M4), 5 → H3-D72, 6 → H3-D74, 7 → H3-D75, 8 (= M5) → H3-D76, 9 (= M6)
  → H3-D78, 10 → H3-D73; should-change: rebuilding `S` → H3-D81, SDK after-steps → H3-D83, silent decisions → H3-D73 and H3-D79, the
  owner page → H3-D84. Reason: one place that shows nothing was lost.
- **H3-D69. `S/HEAD` is a link to `<C>/HEAD`; the profile refuses `branch -m|-M|--move`** (3.12.2, 3.12.4). The first critic's text,
  taken because it is the more specific (the second critic points to it). Reason: a placeholder let a linked worktree check out and
  delete the main checkout's branch (V); with the link the guards match plain git (V, 15 operations; re-run in this pass). This pass's
  probe found that a branch rename replaces the link with a file, and the app runs no rename, so refusing costs nothing.
- **H3-D70. Step 5a refuses a link among the common directory's children, and no host `worktree prune` runs** (3.5.1, 3.12.4): the
  app and the SDK remove the one admin directory they mean through descriptor writes (`HostGitWorktreeAdmin`,
  `HostGitSDKWorktreeAdmin`), and their direct removals of an admin directory by path become the same. The first critic's text, with
  `childLinkOfCommonDirRefused` moved from A to B (the resolver is B's). Reason: git follows the links and its prune deleted folders
  of the user's (V); the hazard exists today and is closed under every option of question h.
- **H3-D71. No host `worktree repair`; the fix-up and the relocator's repair write only the app's own paths, by descriptor**
  (3.12.4). The first critic's text (more specific than the second's pointer to it). `fixUpWorktrees(location:profile:adminDirectoriesBefore:)`
  becomes `fixUpWorktree(location:profile:path:trust:)`; `ProjectRelocator.repairGit` keeps its signature (new part R7). Reason: a
  host repair wrote a `.git` into a folder of the user's, after which the user's own git ran an agent's program (V).
- **H3-D72. The config replay edits a copy and installs it under git's `config.lock` through a descriptor of `C`, only after the
  identity check passed; a renamed subsection is renamed, not removed; pending replays are journaled across a crash** (3.1 step 9,
  3.12.4). The first critic's M4 installed the copy with `SessionFileOpen.replaceEntry` after an `lstat`; this plan takes the second
  critic's condition (after the identity check) and goes one step further than both, by descriptor and under `config.lock`, because
  `replaceEntry` renames by path and the parent can be swapped. The rename rule is the second critic's text. Reason: git's lock
  followed a linked `config` into the user's `~/.gitconfig` (V); a rename's removal dropped the user's own keys.
- **H3-D73. Only the path and flag forms of `rev-parse` are inert; every inert query gets `GIT_NO_LAZY_FETCH=1`; a profiled call's
  lazy fetch in a partial clone is kept on purpose; a work-tree write in a partial clone whose fetch could not match plain git's is
  refused before it starts** (3.3, 3.6.4, 3.12.4, M13). The second critic's text for the inert row, with `--show-cdup`,
  `--show-object-format`, `--local-env-vars` and `--shared-index-path` added because the app uses the second and they are path
  forms. Reason: a peeling `rev-parse` in the plain location fetched and read the repository's URL-scoped keys (V); the profile's fetch
  reads only `S`'s keys, so partial clones keep their counts; and a write that would stop half-way only because of the profile's
  rules is refused while nothing has changed (the first critic's G2.2.4). Step 0b confirmed the lazy fetch through `S` (V, 2.39.5
  and 2.56.1), that no inert form sends a request, and that `GIT_NO_LAZY_FETCH` is honoured from 2.39.4 as well as 2.45.0.
- **H3-D74. `S/config` and `S/global` are written with git's escaping and read back before use** (3.12.2). The second critic's text,
  with the backspace escape and the key-name rule added from git's parser (S0-15 confirms). Reason: an unescaped value would inject a
  program key into the only config the profile reads.
- **H3-D75. The required filter markers are passed as `-c filter.<d>.required=true` only to verbs that stage or check out** (row g
  of 3.6.1), not written into `S/config`. Changes H3-D63. The second critic's text, with `revert`, `am`, `apply --index`, `rm`, `mv`
  and `update-index --add` added to its verb list because they stage too. Reason: in `S/config` the marker broke `status`, the
  turn-end diffs and `stash` (V), contrary to owner answer e2, which this keeps true.
- **H3-D76. A repository's own `core.excludesFile` or `core.attributesFile` outside the repository is copied when it lies outside
  every agent-writable root, and makes the staging verbs unavailable when it lies inside one** (3.12.2, M11b); the claim about missing
  keys is reworded ("never a program run, but possibly a different result, and a different result can leak"). The first critic's
  text for the rule and the second critic's for the rewording. Reason: dropping it committed and pushed a file the user ignores (V).
- **H3-D77. LFS endpoints must be `https`, `ssh` or `http`** (3.11). The first critic's S7 named `https` and `ssh`; `http` is kept
  because owner answer e6 keeps plain `http` for git remotes and a plain-`http` server reaches no local folder. Reason: git-lfs does
  not honour `GIT_ALLOW_PROTOCOL`, and a `file://` endpoint writes into a local folder.
- **H3-D78. `extensions.relativeWorktrees` and `extensions.noop` are carried; `extensions.submodulePathConfig` stays unavailable, and
  that loss is stated** (3.12.2). The first critic's text. Reason: git sets the first itself for honest users; without it every app
  call in such a repository was refused silently.
- **H3-D79. Carrying `merge.ff`, `merge.renames`, `merge.directoryRenames`, `merge.conflictStyle` and rerere is a supervisor
  decision; `branch.*.mergeOptions` is never carried; `everyDocumentedKeyIsClassified` checks the key-by-key pass** (3.12.2). The
  first critic recommended not carrying `merge.ff`, `merge.renames` and rerere; the supervisor keeps them, as the second critic's
  should-change asks to record. Reason: the agent already writes what is merged, so steering the merge adds no reach, and the results
  stay the user's own git's; `mergeOptions` can name a merge program (`-s`).
- **H3-D80. `GIT_OBJECT_DIRECTORY=<C>/objects` for every located call; the repository's lock timeouts are capped at 5 seconds**
  (3.6.4, 3.12.2). The first critic's S2 and S6 (capping chosen over carrying from the user's files only, so honest values survive).
  Reason: `extensions.objectStorage` moves the object store on a git above the ceiling (V); an agent value of hours would stall app
  ref updates. Step 0b confirmed the variable with a local push and a relative alternates entry (V, 2.39.5 and 2.56.1).
- **H3-D81. `S` is built once and refreshed file by file under git's lock protocol; a second builder joins the first; config-writing
  calls and their replays hold a per-`C` actor** (3.12.2). The second critic's text for the refresh, the first critic's S5 for two
  builders. Reason: replacing `S` or `S/config` under a running call loses an upstream or leaves a stale config taken as fresh.
- **H3-D82. Chain 23: no `commit` with nothing staged; `stash push` with a gitlink in the index goes to the owner as question i,
  recommended refuse** (3.12.4, 8.3); the refuse is CONFIRMED BY THE OWNER (option a, 2026-11-16). The first critic's S1 and G4.3. Reason: the commit form closes race-free at no cost; the stash
  form costs some merges in submodule repositories, which is a product choice. Its commit part ("no `commit` with nothing staged",
  for commits with no pathspec only) is SUPERSEDED by H3-D89: step 0b found nvrsion's pathspec commit open under it; the stash part
  stands.
- **H3-D83. The SDK's after-steps: R8 writes the functions, E writes the calls in the SDK runner; the SDK has no identity check, so the
  descriptor checks are its only guard; R8 also owns the SDK's prune call sites** (3.12.7, 4.3). The second critic's should-change.
  **Completed by the check of the third review's edit:** the SDK's `applyReplay` takes `commonIdentity`, which E's runner code takes
  with an `lstat` of `C` before the spawn and passes in; `applyReplay` compares it with the descriptor it opens before it installs
  anything. What the SDK still lacks compared with the app: the app's after-call identity check (3.5.4) and its quarantine; a
  mismatch in the SDK means the replay is not installed and one line is logged. Test `sdkReplayGivesUpWhenCommonIdentityDiffers` (R8).
- **H3-D84. Parts, waves and sizes after the third review** (5.4, 5.7, 5.9; the sizes put to and accepted by the owner in answering question h, 2026-11-16): new part R7 (wave 3); B, C, E, R1, R2, R4, R5, R6 and R8
  grow; `WorktreeManager.swift` is divided by function between K0 and R7; `AppStore.swift` keeps part J as its only writer. Landing 1
  47.0, landing 2 1.0, H3 48.0; question h is rewritten with these sizes, complete lists of what stays exposed and what honest users
  lose under each option, and 1.75 days that every option needs. Supersedes the sizes of H3-D65 and H3-D67's question text. Its
  sizes are SUPERSEDED by H3-D97 (52.75, 1.0, 53.75; 8.4).
- **H3-D85. Question i is put to the owner**, recommended a (refuse); CONFIRMED BY THE OWNER (option a, 2026-11-16). Reason: it costs
  honest users of submodules some merges, a loss the owner has now accepted.

Step 0b (2026-11-16). The supervisor accepted every contradiction of step 0b as fact and asked for each to be applied; the decisions
below are the choices the application needed. Each is a decision the owner may overturn; none changes an owner's answer (8.4 lists
where step 0b touches what the owner was told).

- **H3-D86. Where step 0b landed.** S0-10 → 3.3, 3.12.2, 3.12.4; S0-11 → 3.3, 3.6.4, chain 14, H3-D73, H3-D96; S0-12 → 3.3 (as
  written); S0-13 → 3.1 step 9, 3.12.2, 3.12.4, H3-D90; S0-14 → 3.12.2, H3-D91 to H3-D94; S0-15 → 3.12.2 (the `HEAD` row and the
  escapes), 3.12.4 (chain 23 and the four sites), H3-D89; F-A → H3-D88; F-B → H3-D87; F-C → H3-D89; F-D → H3-D95; F-E → 3.6.4,
  H3-D80; F-F → 3.12.5, H3-D73; acceptance → 3.6.1, 3.6.4; reftable → 3.12.2; regions → 5.9, H3-D97; the five Mac checks → drills O27
  to O31 (6.3). Reason: one place that shows nothing was lost.
- **H3-D87. One `S` per git directory, with a lifecycle** (3.12.2, 3.12.7). `P/main` for the main checkout and a bare location,
  `P/wt-<16 hex of the admin directory's name>` for a linked worktree; every `S` of one `C` links to the same children of `C`; the
  git directory's own carried `config.worktree` keys go into `S/config.worktree-carried`, which `S/config` includes last, and only
  when `<C>/config` sets `extensions.worktreeConfig`; an `S` is built on its git directory's first call, refreshed on its stamps (its
  admin directory's identity and `config.worktree` included), removed with its admin directory by the app's and the SDK's own
  removals and by a sweep at every build or refresh; the replay journal and the per-`C` actor stay per `C`. Reason: step 0b showed a
  shared `S` let one worktree's sparse settings and identity reach another worktree's calls (a merge wrote outside a sparse cone, V);
  the alternative it offered, refusing repositories whose worktrees carry differing keys, would stop honest sparse users. The name is
  hashed so no agent-chosen byte becomes an app path; the include keeps the replay's listings exactly what git's writer changes.
  Cost: about 1.0 written across R1, R6 and R8, and a few kilobytes per worktree. The include of an app-written file is not probed
  (R4's `configWriteFromLinkedWorktreeMatchesPlainGit` proves it).
- **H3-D88. A carried entry may have no value** (4.1, 3.12.2, 3.12.4, 3.6.1). `HostGitKeyValue.value` and
  `HostGitConfigChange.values`' elements are optional; the writer emits a bare name; the listing parser and the read-back keep
  `nil` distinct from `""`; a user entry with no value is passed as `-c <key>`; when a carried key's values hold a valueless entry,
  the replay applies the change only when the old values are a prefix of the new ones and no appended value is valueless (it then
  `--add`s the appended values), and otherwise gives up (corrected by the check of step 0b's revision: it never appends a valueless
  value). Reason: a valueless `[rerere] enabled` or `[core] autocrlf` read `true`
  in git and `false` as `S` wrote it (V, 2.39.5 and 2.56.1); `git config` cannot write a valueless entry, so the replay cannot do
  better without writing the file itself. Cost: 0.25 in A, a share of C's, R1's and R6's growth.
- **H3-D89. Every app commit gets `--allow-empty` from the runner, after a pre-check that found something to commit** (3.12.4, 3.6.2).
  Index commits are decided by `diff --cached --quiet`, pathspec commits by `diff --quiet HEAD -- <paths>` in `runSpliced` batches;
  nothing to commit returns status 1 without spawning; the forms the pre-check does not decide are refused; the SDK, which spawns no
  `commit`, refuses every form but `--allow-empty`. Reason: nvrsion's pathspec commit ran a submodule's filter with no user action
  (V), and no pre-check can decide a pathspec commit race-free, because git computes it from the work tree; `--allow-empty` stops git
  before the child on every outcome of the race. SUPERSEDES H3-D82's commit part. Cost: 0.25 in R2, a share of R6's; a race lost to
  the agent leaves an empty commit on the nvrsion trunk or a ship branch.
- **H3-D90. `worktree remove` runs only with `--force`, after the app's own probe** (3.12.4). The profile refuses the form without
  `--force`; R7 changes the app's three such calls to probe the worktree in its own profile and then force. Reason: the child of the
  non-forced form reads the calling git directory's `S` (V) and, in a race inside one call, a submodule's own config (S); `--force`
  starts no child. The reclaim already forced on the same probe. Put to the owner in 8.4 (2): submodule edits in a removed chat
  worktree are no longer protected by git's refusal. **CONFIRMED BY THE OWNER, 2026-11-16** (8.4 (2), option a). Cost: 0.5 in R7, a share of R2's. The alternative (b of 8.4 (2)) runs the
  removal in the removed worktree's own `S` instead.
- **H3-D91. The key matcher** (3.12.2): five pattern forms (`s.n`, `s.*`, `s.X.n`, `s.**`, `s.X.**`); sections and names compared
  lowercased; a literal subsection byte for byte in `carried` and case-insensitively in `neverCarried`; `neverCarried` wins; a key in
  neither list is not carried. Reason: "`*` stands for one subsection" left section-wide patterns matching nothing (S0-14), so the
  disjointness and classification tests would have passed for the wrong reason; each choice errs to not carrying. Cost: 0.25 in R6.
- **H3-D92. The honest-result keys are decided by one rule** (3.12.2's table): carry pure data that names no program, no file outside
  the repository and no transport, and that git reads from the common directory's config in this layout; never carry otherwise.
  Carried by it: `attr.tree`, `branch.*.description`, `core.usereplacerefs`, `transfer.credentialsinurl`, `submodule.active`,
  `add.ignoreerrors`, `merge.renormalize`, `core.hidedotfiles`, and from the global file into the no-location file
  `init.defaultobjectformat` and `init.defaultrefformat`. Where step 0b's report recommended otherwise (`add.ignoreErrors` as an
  honest loss; `core.useReplaceRefs` or `GIT_NO_REPLACE_OBJECTS=1`; `transfer.credentialsInUrl` from the user's files only), the rule
  decides: each is data, carrying it gives the user's own git's result, and none widens what the agent can reach. Reason: the
  supervisor's rule; the alternative, an honest-loss list, would change what the app commits or merges compared with the user's git.
  Cost: inside R6's 0.5 for the lists.
- **H3-D93. Where the rule does not settle a key, it is not carried** (3.12.2's table): `remote.*.proxy` and
  `remote.*.proxyauthmethod` (a proxy names where a transport connects; from the user's own global file the rule is unclear, and
  per-remote keys there are unusual) and `push.gpgsign` (names no program but makes git run the signing program over agent-chosen
  content, chain 18's class, with no pin row). Reason: the safe side. Cost to honest users: a per-remote proxy is not used (the
  user's `http.proxy` is), and pushes are not signed; adding a pin row d for `push.gpgSign` from the user's files is the way to undo
  the second if the soak shows users who need it.
- **H3-D94. The fsck keys are carried from the user's system and global files only** (open point 10.22; step 0b's recommendation):
  `transfer.fsckobjects`, `fetch.fsckobjects` and `fetch.fsck.*` (`fetch.fsck.skiplist` is a file, never). Reason: they name nothing,
  and dropping them silently skipped the user's integrity check on app fetches; the repository's own values are left out because an
  agent could use them only to relax a check on objects from a server it chose. Cost: none beyond the list; a repository-local fsck
  setting does not apply to app fetches.
- **H3-D95. A bare location is supported in the profile, with `core.bare = true`** (3.12.2). Reason: 3.5.1 step 7 makes a bare
  repository outside every agent-writable root a location, and `S/config` said `core.bare = false`, so git treated it as a work tree
  (V); no production code makes a bare location, but three tests run `rev-parse --verify` in a bare remote through the app runner
  (`PullRequestFlowTests.swift:50` and `:110`, `AutoshipPushTests.swift:44`), and the user may run app git where a bare repository
  is. Refusing profiled calls there would break those tests for no gain. `core.bare = true` through `S` is not probed; R4's
  `bareLocationProfileStaysBare` proves it. Cost: one parameter of `configText`, inside R1's growth.
- **H3-D96. `config` is an inert query only in its read forms** (3.3). Reason: `config --blob` reads an object, so it can start a
  partial clone's lazy fetch (V), and a set form in the plain location would write `<C>/config` by path (chain 28); profiled, both read
  `S`'s keys and a set form is replayed. The app runs neither (C). The sentence that `ProjectCloner.initRepo` uses set forms was wrong
  and is removed. Cost: inside C's 0.25.
- **H3-D97. Parts, waves and sizes after step 0b** (5.3, 5.4, 5.6, 5.7, 5.9). No new part; A, C, R1, R2, R4, R6, R7 and R8 grow;
  `GitPromotionSafety.swift` goes to R7 and three more `LaneWorktree.swift` regions to R8, so every file keeps one writer except
  `WorktreeManager.swift` (K0 and R7 by function) and `AppStore.swift` keeps part J, in wave 5, as its only writer; the freeze begins
  by re-reading every region at the dispatch commit. Landing 1 52.75, landing 2 1.0, H3 53.75. Reason: the parts that own the changed
  code. SUPERSEDES the sizes of H3-D84 (not its parts or waves).
- **H3-D98. The admin directory's name is taken from the `<C>/worktrees` listing, matched by identity** (open point 10.24; decided
  2026-11-16 as recommended; the owner may overturn it like any supervisor decision). `S = P/wt-<hash of the name>` is built from the
  name of the listed entry whose identity equals `HostGitLocationIdentity.admin`, never from the spelling in the worktree's `.git`
  pointer, and the sweep hashes the same listed names. Reason: on a case-insensitive disk (APFS by default) a pointer naming
  `worktrees/Foo` reaches an entry listed as `foo`; hashing the pointer's spelling made the sweep remove the live `S` at every build
  and the call's `S` rebuilt at every call (no program runs, the profile thrashes). Cost: inside R1's 0.5 for the per-git-directory
  layout; R1's `profilePerGitDirectoryNamesAndLinks` gains a case-differing pointer. Not probed on APFS.
- **H3-D99. A repository's profile folder is removed by a sweep at launch once the repository is no longer recorded** (open point
  10.25; decided 2026-11-16 as recommended; the owner may overturn it). At launch, under each actor, every `<dataRoot>/host-git/<h>`
  whose `h` is no recorded common directory's hash is removed by the descriptor removal the per-git-directory
  sweep uses (a link is removed as an entry, never followed); part R1. AMENDED 2026-11-16 by H3-D117: the SDK root's folders
  (`<dataRoot>/host-git/sdk`) are not swept; only the app's own. Reason: nothing removed a whole `P` when its `C` stopped
  being recorded (a safe-move, a project removal, a relocation); disk only, a few kilobytes per worktree, and no call can use such an
  `S`. Cost: 0.1 in R1. It does not change that `S/global` is derived once per common directory (3.6.5): a user `includeIf
  "gitdir:…"` pattern that matches only a linked worktree's admin directory differs from plain git (data keys only), as 10.25 says.
- **H3-D100. The five `locked`-file sites of `LaneWorktree` go to part R8, by descriptor, with the registry check** (open point
  10.26; decided 2026-11-16 as recommended; the owner may overturn it). `move`'s creation of `<admin>/locked` and its `defer`,
  `clearMovingLock`, `remove` (two sites) and `unlock` call two more `HostGitSDKWorktreeAdmin` functions, which create and remove
  `locked` only in a direct child of a checked `<C>/worktrees` that is a registry entry of that common directory, as R8's other
  descriptor sites do. Reason: `admin` comes from the lane's `.git` file with no registry check and `FileManager.removeItem` removes
  a directory recursively, so a lane `.git` naming a folder of the user's that holds an entry called `locked` lost that entry, and
  `move` could create a file `locked` in any folder the user can write; same kind as `pointAdmin`. Cost: 0.25 in R8 (4.25); no
  public signature changes; a lane whose `.git` names no registered admin directory can no longer be locked or unlocked by the SDK.
- **H3-D101. The e7 exemption does not carry keys kept in a worktree's own `config.worktree`; the loss is accepted** (open point
  10.27; decided 2026-11-16 as recommended; the owner may overturn it, and it narrows his answer e7, so 3.6.6 states it). For
  an exempt location `S/config` carries the e7 keys from `<C>/config` and the user's files only; a never-sandboxed project that keeps
  its `core.sshCommand`, credential helper or signing keys in a linked worktree's `config.worktree` (with `extensions.worktreeConfig`)
  gets the global values or the default for those keys in that worktree's app calls. Reason: carrying program-naming keys out of a
  file in an admin directory widens what the exemption reads for the few users who keep per-worktree identities, and the loss is
  honest with no security effect; `config.worktree-carried` stays data keys only (H3-D87). Cost: no size; one sentence in 3.6.6. The
  user's way out is to move the keys to `<C>/config` or the global file.
  **Sizes after H3-D98 to H3-D101** (5.7): written 44.5 + 0.1 + 0.25 = 44.85; landing 1 53.1; landing 2 1.0; H3 54.1. SUPERSEDES the
  sizes of H3-D97 (not its parts or waves).

The dispatch check (2026-11-16). A worker read this plan against the tree at `bc51b9825` to prepare dispatch and listed what would
trip the writers (its sections "Checks against the tree" and "Ambiguities and contradictions"). Every item is settled below or in
place in the text. H3-D102 to H3-D112 apply the supervisor's instructions for that check; where an instruction left the form open,
the smallest consistent form was chosen and the decision says so. H3-D113 to H3-D115 are choices the check needed beyond them. Each
is a decision the owner may overturn; none changes an owner's answer, and H3-D116 says where the sizes touch what the owner was told.

- **H3-D102. The freeze is code** (4, 5.3, 5.6, 5.9; the supervisor's instruction). Wave 0 is one worker who (a) re-reads every edit
  region at the dispatch commit and corrects the plan's hints, and (b) writes every new declaration of section 4 (new types,
  functions and extensions; not landing 2's block) into its final file as compiling stubs, on both sides, `fatalError("H3 part <X>:
  not yet written")` naming the part that fills each, a stored constant whose value section 4 does not give initialised by a
  trapping closure, nothing new `public` in the hydrangea package; changes to existing declarations stay with their parts. Both
  packages compile on the Mac before wave 1, and the stubs are one commit. Each declaration's file is stated (`HostGitQuarantine` in
  `HostGitTrust.swift`; the actor `HostGitUserProgramCache` in `HostGitUserPrograms.swift`, the struct `HostGitUserPrograms` being
  part A's). Reason: parts in one wave needed each other's declarations (E and R8), and a compiling freeze removes that ordering
  problem for every wave. Cost: the freeze grows from 1.5 to 2.0 (about 0.75 for the code and one compile cycle, less about 0.25 for
  the key lists and fixture, which move to R6, H3-D108). SUPERSEDES rule 6 of 5.9 as first written (each part wrote its own
  declarations first). The owner may overturn it: the freeze would again be frozen text, each part writing its own declarations
  first, with the waves' declaration gates of H3-D53 and H3-D97 (freeze 1.5, a longer calendar).
- **H3-D103. The waves after the code freeze** (5.9, 5.7's calendar). The waves keep their parts and order as the dispatch order;
  each next part is dispatched as a slot frees, with no declaration gate; part J alone waits for the check of waves 1 to 4 with their
  suites (H3-D28, H3-D53 unchanged); F and R4, which write tests only, no longer wait for it; the integration worker runs a part's
  suite once the parts it reaches are done (rule 8); wave 1's check of A becomes part of wave 0's compile. Reason: the smallest change
  that follows from H3-D102; nothing else in the old gates was about behaviour. Cost: none in engineer-days; the calendar shortens to
  about 12 working days of writing after wave 0 (about 20 in all with wave 0, integration, review and fixes). SUPERSEDES H3-D53's
  compile check after wave 1 and the declaration gates of H3-D53, H3-D65 and H3-D97 (their writers, five-writer limit, rolling checks
  and J last stand). The owner may overturn it: the waves would again be dispatched one after another, at no saving in size.
- **H3-D104. `profileDirectory` is split into path arithmetic and a resolver by identity** (3.12.2, 3.12.7, 4.1, 4.2; the
  supervisor's instruction, applying H3-D98). Pure: `HostGitProfile.profileDirectory(commonDirectory:adminDirectoryName:dataRoot:)`
  and `repositoryKey(commonDirectory:)`, SDK `HostGitSDKProfile.profilePath(commonDirectory:adminDirectoryName:root:)`. Impure:
  `HostGitProfile.listedAdminDirectoryName(location:identity:)` and SDK `listedAdminDirectoryName(commonDirectory:gitDirectory:)`,
  which list `<C>/worktrees` through a descriptor and match by identity. Callers: R1's builder and the SDK's builder use both; `sweep`,
  `HostGitWorktreeAdmin.prune` and the SDK's `prune` hash names they listed; `removeAdminDirectory` (app and SDK) matches the entry it
  opened by identity and uses the listed name; R2's and E's removal after `worktree remove --force <path>` take the listed name
  before the spawn (the admin directory is gone after it), in `HostGitAfterCall.removedAdminDirectoryName` for the app. Reason: the
  pure function as frozen hashed the pointer's spelling, which H3-D98 forbids, and the removal after `worktree remove` read
  `<path>/.git`. Cost: none (inside R1's and R8's per-git-directory work and R2's removal). The owner may overturn the form (one
  impure function in place of the pure and the listing one), not H3-D98's rule, which it applies.
- **H3-D105. The launch recovery has one declared home, and the per-`C` actor a declaration** (3.12.2, 3.12.4, 4.1; the supervisor's
  instruction for J's call). `HostGitLaunchRecovery.run(worktrees:trust:dataRoot:probe:)` in R6's file is part J's one call from
  `recoverInterruptedGitOperations` (J loads the sessions' worktree paths); `completePendingReplay(location:identity:dataRoot:probe:)`
  is the one implementation of a pending replay, used by it and by the runner (R2) before the next profiled call;
  `HostGitProfile.fixUpWorktreeAtLaunch(location:path:dataRoot:trust:)` rewrites a pointer naming any `S` of its repository;
  `HostGitReplayJournal` records which `S` the call ran in; and the per-`C` actor is `HostGitRepositoryLock` in R1's file, an async
  lock per repository hash, not reentrant. Reason: the journal and the launch fix-up were written before step 0b made `S` per git
  directory, so neither knew which `S`; the actor was shared by R1, R2 and the launch step with no declaration. The launch fix-up does
  not repeat the `config.worktree` copy (the calling git directory is unknown): after a crash between a `worktree add` and its fix-up
  in a repository with `extensions.worktreeConfig`, the new worktree lacks the copied keys (data only). Cost: none (R6's journal and
  launch fix-up, R1's actor and R2's completion were already sized). The owner may overturn the accepted loss (the journal would
  then also record the calling git directory, so the launch fix-up repeats the copy: about 0.1 in R6), or the files chosen.
- **H3-D106. The launch sweep's caller is part J's one launch call** (3.12.2, 4.1, 5.3 J; the supervisor's instruction to choose).
  `HostGitReadRepository.sweepUnrecordedRepositories(dataRoot:)` (R1's file) is called once by `HostGitLaunchRecovery.run` (R6's
  file), which part J calls from `recoverInterruptedGitOperations` in `AppStore+GitRecovery.swift`, an existing launch path started
  by `runDeferredStartupMaintenanceOnce` (`AppStore.swift:5412`). So `AppStore.swift` gains no line. It sweeps `<dataRoot>/host-git`
  only, not the SDK root `<dataRoot>/host-git/sdk` (AMENDED 2026-11-16 by H3-D117), only entries named by 16 hex digits, each under
  that hash's lock with the trust re-read inside it; LOG13 gains `event=swept`. Reason: J's file already holds the launch call, and `AppStore.swift`'s one writer
  then needs no new region. Cost: none beyond H3-D99's 0.1. The owner may overturn the caller (a line in `AppStore.swift`, J's) or
  the sweep of the SDK root (then the SDK's folders of unrecorded repositories stay on disk; H3-D117 has made that the decision).
- **H3-D107. The two SDK functions for `locked` files** (3.12.4, 4.2; the supervisor's instruction, applying H3-D100).
  `HostGitSDKWorktreeAdmin.createLockedFile(commonDirectory:named:contents:)` and `removeLockedFile(commonDirectory:named:)`, with
  `commonDirectory` and `name` derived from the lane's admin directory as for `writeGitdir`; the registry check is that the entry's
  `commondir` names that common directory; removal only of a regular file. Reason: H3-D100 sized them without signatures. Cost: none
  beyond H3-D100's 0.25. The owner may overturn the signatures, not H3-D100.
- **H3-D108. The key lists and the documented-key fixture have one owner, part R6, and the counts are withdrawn** (3.12.2, 5.4 R4
  and R6; the supervisor's instruction). The fixture is `Tests/NucleicCoreTests/Fixtures/git-config-keys.txt`, generated by R6's
  writer in a Linux scratch container from git at the newest 2.56.x release built from source, with `git help --config`, normalised,
  committed with a header naming the version, the command, the date and the counts. `HostGitProfileKeys` has five constants, three
  that classify (`carried`, `neverCarried`, `irrelevant`) and two that change the source (`userFilesOnly`, `exemptOnly`); "the three
  lists" means the classifying three. Step 0b's figures (525 keys; 162, 81, 4 and 507) do not add up as counts of keys and cannot be checked now; they
  are removed, and the counts are fixed when the fixture is generated. Reason: the freeze was to freeze lists that R6 was sized to
  write, from a fixture nobody owned and step 0b's report did not reproduce. Cost: +0.25 on R6 (4.25) for producing the fixture; the
  freeze no longer does it. The owner may overturn the owner, the path or the source of the fixture (for example the documentation
  files read directly, as S0-14 read them).
- **H3-D109. `excludeNucleicDir` goes to part R7, by descriptor** (5.4 R7, 5.6, 5.9; the supervisor's instruction). R7 owns
  `GitWorktreeManager.excludeNucleicDir(inRepoRoot:worktreeBase:)` (440-469 at `bc51b9825`), which read `<C>/info/exclude` by path
  (following a link, blocking on a FIFO) and wrote `info/exclude` by path inside an agent-writable `C`; it now resolves the location,
  opens `C` with its identity, creates or opens `info` with the new `HostGitDescriptorFiles.openOrCreateDirectory(named:in:mode:)`
  (R6's file, four lines), and reads and replaces `exclude` by descriptor; failures stay silent as today. Reason: the same rule as
  R7's other sites (every write into an agent-writable git directory by descriptor), in the file whose division gives R7 the
  worktree administration. Cost: +0.25 on R7 (1.25), with test `excludeNucleicDirNeverWritesThroughALink`. The owner may overturn
  it: `excludeNucleicDir` would keep writing by path into an agent-writable `C` (`try?`, silent), −0.25.
- **H3-D110. Drills O27 and O28 are the owner's, and the freeze does not wait for them** (6.3; the supervisor's instruction). Workers
  cannot run git on the Mac. Neither outcome changes a declaration: O27 decides only how `configText` writes a valueless entry (R1's
  body; `HostGitKeyValue.value: String?` represents it either way), O28 only whether `refusedArgument` and `commitPrecheck` refuse
  nvrsion's pathspec form (R6's bodies) and how part H's `land` commits; `HostGitCommitPrecheck` and `refusedArgument(in:)` already
  express a refusal. Both drills now say "report it before landing 1 is cut into a build". Reason: the freeze is declarations, and
  these are behaviour. Cost: none. If O28 fails on Apple's git, refusing nvrsion's per-edit commit in repositories with a submodule
  would be a product loss to put to the owner then, as 8.4 (1) describes. The owner may overturn it: the freeze would wait for his
  O27 and O28 results.
- **H3-D111. `version` is a no-location call, not an inert query** (3.3, 4.1, 4.2; the supervisor's instruction to decide). It is
  removed from `inertQueryVerbs` in both copies. Reason: 3.5.1 step 2 never gives `version` a location, so `profileKind(of:hasLocation:
  false)` returns `.noLocation` before the inert list is read; the list's entry was dead, and the parity test would have compared it.
  The version probe of `HostGitExecutables` does not go through the runner and is unaffected; no production code runs `git version`
  through a runner (C, at `bc51b9825`). Cost: none; C's `profileKindTable` checks it. AMENDS H3-D55's inert list (which named
  `version`). The owner may overturn it: `version` back on both lists, a dead entry the parity test compares.
- **H3-D112. Every `@Suite` line of a listed file gets the trait; E's SDK test files are listed in the plan; the lane mesh helper is
  edited once** (5.3 D and E, 5.6, 5.9; the supervisor's instruction to say which line). Six app files have several `@Suite` lines;
  each gets the trait on all of them (a trait only sets a task-local). E's twelve hydrangea suite files are named in 5.3 (from step
  0's survey, `.orchestra-notes/h3-step0.md`); the thirteenth file of that survey, `HydrangeaLaneTestMesh.swift`, has no suite and
  is used by about twenty `HydrangeaNodeTests` suites, so E wraps its one local `clone` in `HostGitHardening.$testLocalTransport`
  instead of adding the trait to every user. Reason: the smallest edits that keep every listed local remote working; the mesh's users
  were not in step 0's list. Cost: none (inside T4's 0.25). The owner may overturn the scope (only the `@Suite` lines that need a
  trait, traced suite by suite; the trait on each of the mesh's users).
- **H3-D113. Part K0 takes the index lock and writes the index back through a descriptor of `GIT_DIR`** (3.14, 5.3 K0; beyond the
  instructions: the check's open question for review angle 4). Steps 2, 3 and 6 use R6's `HostGitDescriptorFiles` (`openDirectory`
  with the location's identity, `lock`, `readRegularFile`, `commitLock`, `abandonLock`) in place of `SessionFileOpen.createExclusive`,
  `readRegularFile` and `replaceEntry` by path. Reason: by path, a `GIT_DIR` renamed and replaced by a link before the lock would have
  made the app create `index.lock` and replace a file named `index` in any folder the user can write; every other write into an
  agent-writable git directory is by descriptor (3.12.4, H3-D72), and the header promises it. Cost: +0.1 on K0 (2.35), with test
  `indexWriteNeverFollowsALinkedGitDirectory`; K0 now consumes R6's declarations, which wave 0 compiles. The owner may overturn it:
  K0 by path through `SessionFileOpen`, as first written, −0.1.
- **H3-D114. The SDK copy has `userFilesOnly` too** (3.12.7, 4.2; beyond the instructions). `HostGitSDKProfile` listed `carried`
  and `neverCarried` only, so its `S` would have carried a repository's own `http.**` and fsck keys, which the app carries only from
  the user's files. Reason: stating the lists consistently (H3-D108) showed the gap; F's `profileKeyListsIdentical` now compares the
  three. Cost: none (inside R8's 0.25 for the lists). The owner may overturn it: the SDK's `S` would carry a repository's own
  `http.**` and fsck keys (data keys; the SDK contacts no remote), a declared difference in 4.3.
- **H3-D115. On Windows the descriptor code has the Foundation fallback by path** (4.1 `HostGitDescriptorFiles`; beyond the
  instructions: the check found `SessionFileOpen.createExclusive` POSIX-only). The descriptor functions of R6 (and their callers in
  K0, R7) and R8's SDK copies are `#if !os(Windows)`; on Windows, which is read and not compiled, the same signatures fall back to
  Foundation by path, as 5.1 asks of every POSIX call. Reason: Windows keeps today's behaviour and none of the protection; it is
  unproven anyway (10.7), and the Windows port supplies a handle-based form. Cost: none. The owner may overturn it: the descriptor
  code would refuse on Windows instead (the app's git writes there unavailable until the port).
- **H3-D116. Sizes after the dispatch check** (5.7). Written 44.85 + 0.1 (K0) + 0.25 (R6) + 0.25 (R7) = 45.45; freeze and
  integration 3.25 + 0.5 = 3.75; review 5.0. **Landing 1 = 45.45 + 3.75 + 5.0 = 54.2** (+1.10), landing 2 1.0, **H3 55.2**; with
  H3-1 about 57.7. The owner answered 8.4 (3) "proceed as revised" at 53.10 (H3 54.10); that answer and its figures are not changed
  here, and the growth of 1.10 is reported to him through the supervisor. SUPERSEDES the sizes of H3-D101's note (not its parts or
  waves; H3-D103 changes the waves' gates). The sizes follow from the decisions above; the owner overturns them by overturning those
  (each says its size), or by asking for less in landing 1.
- **H3-D117. The app's launch sweep clears only the app's own profile folders and never touches `<dataRoot>/host-git/sdk`**
  (3.12.2, 4.1, 5.3 J, 5.4 R1; the supervisor's decision, 2026-11-16; the owner may overturn it). A check found that the sweep as
  written (H3-D99, H3-D106) also cleared the SDK's root: it could delete a folder a running SDK git call is using (the call then
  fails; data only, no program runs), and at every launch it removed SDK folders whose hash is not a recorded repository's, which
  the SDK then rebuilds. Reason: the app does not know which SDK profile folders are in use, and the two sides are not known to derive
  a repository's hash from the same canonical path. Cost: SDK profile folders of repositories no longer used stay on disk (a config
  file and a few links each); listed as open point 10.28 for landing 2 or for a sweep on the SDK's side, not built in landing 1.
  Size: unchanged. Test: R1's `launchSweepRemovesProfilesOfUnrecordedCommonDirectories` adds "a folder under the SDK's root survives
  the sweep". AMENDS H3-D99 and H3-D106 (their SDK-root part). The owner may overturn it: the sweep would take the SDK root back, with
  the in-use problem solved first.

After wave 0 (2026-11-18). Wave 0's stubs compiled, and a check found every signature equal to section 4
(`.orchestra-notes/h3-wave0-check.md`). Before the seventeen writers of wave 1 onward start, the supervisor settled three places
where two parts would otherwise guess differently, and recorded one change made at the compile. Each is a supervisor decision the
owner may overturn; none changes a frozen signature or an owner's answer.

- **H3-D118. Which repository hash goes where** (3.10, 3.13, 4.1, 5.3 B, C, D and K0, 5.4 R2 and R6; the supervisor's decision,
  2026-11-18; the owner may overturn it). `HostGitQuarantine` is keyed by `HostGitProfile.repositoryKey(commonDirectory:)` (16 hex
  digits), like `HostGitRepositoryLock` and the folder `P`. Every `repositoryHash:` associated value of `HostGitRefusal`, every
  `repo=` of 3.13 and anything shown to a person use `HostGitNotices.repositoryHash(commonDirectory:)` (8 hex digits); the 16-digit
  key is never logged, thrown, posted or shown. Both functions are pure and hash the UTF-8 bytes of the same canonical string
  (`HostGitLocation.commonDirectory`), so the short hash is the key's first 8 digits (R6's test `repositoryKeyExtendsTheLogHash`).
  `HostGitQuarantine` logs nothing; the part that adds a key (D after a failed after-call check, K0 in `beforeCommit`) holds the
  common directory and logs LOG6, posts M5 and throws `quarantined` with the short hash; D checks the set before every located
  spawn. Reason: the quarantine set must tell repositories apart inside the process, as the lock does, and a collision of 8 digits
  would stop git in an innocent repository until restart; a refusal's hash is only logged (it is the `repo=` of LOG2 and LOG6),
  and the frozen label `repositoryHash:` is the name of `HostGitNotices.repositoryHash`. The frozen declarations leave both
  answers possible (every producer holds the common directory and can compute either; no consumer maps a refusal's hash back to
  the set), so this follows from the values' uses; no signature changes. Cost: none (one hash call more per located spawn; one test
  line in B, one test in R6). The owner may overturn it: the quarantine by the 8-digit hash, as the check suggested, accepting the
  collision.
- **H3-D119. The text of every `HostGitRefusal` case, and where the display name comes from** (3.10, 4.1 `HostGitRefusal` and
  `HostGitNotice.detail`, 5.3 A and J, 5.4 R2, R5 and R6; the supervisor's decision, 2026-11-18; the owner may overturn it).
  Section 3.10's new table of refusal texts gives `description` for each case, mapped to M3 and its variant, M5, M6 with its
  variant, M8, M11, M11b, M13 and M14, and written new, in the same voice, for `location(.noRepository, _)`,
  `shallowWriteInProfile` and `verbRefusedInProfile`. Part A holds no display name, so the texts say "this repository" or "the
  project folder"; no part substitutes the name into `description` later. The name appears only in the banner, which part J writes
  with `AppStore.hostGitNoticeText(_:projectName:isNucleicControlled:)` from a `HostGitNotice`, finding the project by the notice's
  `commonDirectory`, never by the short hash. No path an agent controls reaches a text: the texts carry no path, hash, URL, value or
  key name; the only strings taken from a case are app-fixed (a `HostGitLocationRefusal` raw value, a fixed phrase per
  `HostGitProfileFailure`), and `flag` and `argument` are shown only when they are at most 40 characters of ASCII letters, digits,
  `-` and spaces, `refusedArgument(in:)` returning an entry of its own table and R2 passing the matched `shallowWritingFlags` entry
  without its value. `gitLFSMissing` carries no reason, so its text covers both a missing git-lfs and R5's refused endpoint; the
  banner keeps M6 and its variant apart by the notice's `detail` `endpoint`. Reason: A's writer, R2, R5 and J would each have
  written their own wording and their own substitution; section 4 gave text for two of the eight cases. Cost: none (inside A's
  `description`, J's texts, R2's and R5's refusals); test `refusalTextsNameNoPathHashOrValue` in A. An existing error path that shows
  `error.localizedDescription` is covered by the `LocalizedError` conformance that H3-D122 decided. The owner
  may overturn the wording, or ask for exact endpoint text (a new case or an associated value on `gitLFSMissing`: a signature
  change).
- **H3-D120. The two app test traits are filled in wave 1 by a part of their own, D0** (4.1 `Support.swift`, 5.3 D, D0 and H, 5.7,
  5.9 rules 4 and 8 and the waves; the supervisor's decision, 2026-11-18; the owner may overturn it). Part D0 (0.1 day, wave 1)
  writes the bodies wave 0 stubbed in `Tests/NucleicCoreTests/Support.swift` and one test in a new
  `Tests/NucleicCoreTests/HostGitTestTraitsTests.swift`: `LocalGitTransportTrait` runs the test inside
  `HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone)`, `HostGitTestTrustTrait` inside
  `HostGitTrust.$testTrustedPrefixes.withValue([GitWorktreeManager.canonical(ProjectCloner.controlBase) + "/nucleic-tests-"])`,
  both `#if DEBUG`, the two `static var`s returning `Self()`. They need only wave 0's stored declarations and existing code, and
  reach no stub. From D0's report on, any part may name them; D keeps every `@Suite` edit it owns and its size. Rule 8 runs D0's
  suite at once and every suite naming a trait only after D0. Reason: as written, the traits trapped until part D in wave 4, while
  section 4 said "no suite names them until part D fills them" and part H (wave 3) owned a `@Suite` line on which it "adds" a
  trait if S0-6 listed the file; the new test files of wave 2 and 3 parts that build a control-base fixture could not name the
  trait either. (H's entry already concluded that it adds none; it may now add one safely.) Cost: +0.1 written; landing 1 54.30,
  H3 55.30 (5.7); the calendar's end is unchanged. The owner may overturn it: the traits would stay D's, and no part before wave 4
  could name them (H's line and the waves 2 and 3 test files without a trait until D), −0.1.
- **H3-D121. `AppStore.hostGitNoticeText` is `nonisolated`** (4.1 `AppStore+HostGit.swift`, 5.3 J; a change made at wave 0's
  compile check, recorded by the supervisor, 2026-11-18; the owner may overturn it). The declaration is
  `nonisolated static func hostGitNoticeText(_:projectName:isNucleicControlled:) -> String`. Reason: it is a static member of a
  main-actor class and a pure function of its arguments; nothing in the plan needs it on the main actor (the sink hops to the main
  actor before `presentHostGitNotice`, which calls it), and tests call it directly without `@MainActor`. Cost: none. The owner may
  overturn it: the function would be main-actor isolated as first frozen, and J's text tests `@MainActor`.

- **H3-D122. `HostGitRefusal` also conforms to `LocalizedError`; the SDK's `HostGitSDKRefusal` does not** (4.1 `HostGitRefusal`,
  3.10, 5.3 A; the supervisor's decision, 2026-11-18; the owner may overturn it). `HostGitRefusal` is declared
  `Error, LocalizedError, Sendable, Equatable, CustomStringConvertible`, with `var errorDescription: String? { description }`
  written with that one-line body in `HostGitTypes.swift` by the worker who touches up the stubs; part A writes `description`
  (H3-D119) and its tests pin both (`error.localizedDescription == description` for every case). Reason: the app's error paths
  read an error three ways. Of 147 `localizedDescription` sites in `Sources/NucleicCore` and `Sources/NucleicApp`, the GitHub
  cards (`GitHubActionsCard.swift:237`, `GitHubBranchesCard.swift:130`) and many `AppStore.swift` sites (`:8969`, `:16828`,
  `:26453`) show a thrown error that way; 37 use `String(describing: error)` (`AppStore.gitRemoteErrorMessage`,
  `AppStore.swift:4411`); and `AppStore.swift:4405` is a typed `as? GitError` catch. The runner's `GitError` conforms to
  `Error, Sendable, Equatable` only, so those paths already show Foundation's generic text for it; with this conformance a refusal
  reads correctly whichever way it is read, and no existing path is edited. `LocalizedError` does not change
  `String(describing:)`, which keeps using `description`. The declaration is internal to the app, not part of the hydrangea
  package's public surface. Cost: none (one line; no size change). **The SDK's `HostGitSDKRefusal` (`package`, `String` raw
  values) is left as declared.** No SDK path turns an error from its git runner into text through `localizedDescription`: the
  git runner's own sites (`GitRunner.swift:189, 306, 466`) wrap a `Process` spawn error, the other sites
  (`HydrangeaNodeLanes.swift:7470`, `HydrangeaLaneSessionDirectories.swift:434`, `HydrangeaServerLifecycle.swift:338`) wrap
  `FileManager` or claim-rebuild errors, and the one place that renders an arbitrary error (`SessionTransferCoordinator.swift:468`)
  uses `String(describing:)`, which gives the case name as before. If a later SDK path reads `localizedDescription` for a
  refusal, add the conformance then: one line, and not a signature change for the app. The owner may overturn it: the app type
  would be `CustomStringConvertible` only, as first frozen, and every path that reads `localizedDescription` would need
  `String(describing:)` (the open point at the end of H3-D119).

- **H3-D123. One function writes every app-side log line: `HostGitNotices.log(_:dedupeKey:)`** (4.1 `HostGitNotices`, 3.13, 5.3 C;
  the supervisor's decision, 2026-11-18; the owner may overturn it). Missing: 3.13 lists several lines as deduplicated per
  10 minutes, and no frozen declaration let a part write one; `post(_:)` de-duplicates notices for the banner, not log lines, so
  each part would have made its own logger and state. Added: `static func log(_ line: String, dedupeKey: String?)`, a stub in
  `HostGitNotices.swift` after `post(_:)` (`fatalError("H3 part C: not yet written")`), filled by part C, with the key forms in
  3.13. The first use is part A's snapshot line `LOG2 verb=snapshot reason=root-is-link`, so A's tests on that path run only after
  part C. The SDK side is unchanged. Cost: about 0.05 day inside C's size; no size change. The owner may overturn it: each part
  would hold its own `Logger` and state.

**AS BUILT, rounds 6f to 6k (as-built pass of 2026-11-26).** The decisions below continue the numbering of H3-D123. Each was made by the
supervisor (or, where it says so, by the owner) in the round plan named; the owner may overturn any of them. Rounds 6f to 6h were merged
into `dev` on 2026-11-24 as part of the one squash of `nucleic/tidy-coral-lynx-jkxd`. **Rounds 6i, 6j and 6k are written, compiled, tested and
reviewed on the session branch `nucleic/humble-river-wren-of38` and are NOT committed and NOT merged into `dev`** (the supervisor commits with the
owner's approval). Dates are the notes' (the Mac's clock). A decision is marked with the round that made it, the rounds that revised it, and, where
a closure audit or a writer's report says it was built differently from its text, **BUILT DIFFERENTLY** with the difference. A decision a
later one supersedes is marked SUPERSEDED, with the number that replaces it, and stays. "Switch" names the one place that changes the decision.
**H3-D124 to H3-D172 are as the plans of 6f, 6g and 6h state them, corrected by the writers' reports and the integrations; they were not
re-audited in a closure audit** (the closure audits start with 6i); H3-D173 to H3-D226 are as the closure audits of 6i, 6j and 6k found them.
The last number is **H3-D226**; **H3-D227 belongs to round 6l and is not built** (see "ROUND 6l AND THE FINAL INTEGRATION: TO BE FILLED", below).

*Round 6f (plan of 2026-11-19; built and proved 2026-11-19, integration 6a).*

- **H3-D124. Clones and inits inside agent-writable roots run in an app-owned staging folder and are moved into place** (3.12.3; round 6f;
  revised in 6g, and again by H3-D164 in 6h). `<realpath(data root)>/host-git/staging/<pid>-<uuid>` lies outside every root; git starts there
  by descriptor with the operand `.`; the finished clone is moved into the held parent by one no-replace rename (`renameatx_np`, `RENAME_EXCL`).
  **As revised in 6g (the form built):** the destination name is reserved before git runs, by an empty folder made exclusively in the held
  parent (a name already taken refuses before git, with no record and no quarantine), and the finished clone replaces it by one plain rename,
  which the kernel allows only onto an EMPTY folder; a move that fails because something is at the name is M31 (recorded, quarantined), any other
  failure a plain failure; a clone whose parent the user renamed during the call is removed and refused (M31). A clone across devices is refused
  before git runs (M39, log `code=across-volumes`); an `init` across devices runs in place (`hostgit.setup.inplace`, a stated window) and throws M31
  after recording when a plant is found, as a staged one does. The launch sweep removes the staging entries of dead processes (`kill(pid, 0)` →
  `ESRCH`), once per process **and** staging path (not once per process: tests use a data root each); a reused pid's folder stays (a leak, stated).
  Measured on APFS in integration 6a: `RENAME_EXCL` refuses a file, an empty folder, a full folder, a link and a dangling link; staging is left empty
  on every path. **BUILT DIFFERENTLY from the 6f text** (by its own revision in 6g, as listed). Switch: `HostGitSetupStaging`.
- **H3-D125. The worktree checkout's start-up `chdir` is an accepted limit of landing 1** (round 6f). The window (sub-millisecond, not triggerable)
  between git's start-up `realpath` and its `chdir` in a held work tree is documented at `HostGitHeldWorkTree.heldFolder`; no code.
- **H3-D126. A failed user-programs probe means "unknown": commit-making calls are refused** (round 6f). The refusal is
  `.profileUnavailable(.unreadableConfig, …)` (M11 reason `unreadable-config`), posted by `signingDecision` with no exemption condition; helpers and ssh
  are simply absent for other calls.
- **H3-D127. The signing key pinned from the user's own files** (round 6f; revised in 6g and 6h). With signing on from the user's files and no
  key named, openpgp and x509 sign as the caller's or the user's own address (`user.signingKey` pinned), never as the repository's identity when
  either exists. **As built (6g):** the pinned key is `<address>` (exact match for gpg and gpgsm); **ssh signing is never pinned**. When the pin
  comes from the user's own address and the repository's committer address differs, the `signingSkipped` notice with detail `pinned-identity` (M45)
  says which identity signs and how to set a per-folder identity in the user's own files. **6h:** M45 says that the commit carries the project's own
  identity while it is signed with the user's key; the user's per-folder setting chooses the key, not the identity.
- **H3-D128. The user's own repository-state conditional includes stay git's** (round 6f). `hasconfig:` and `onbranch:` includes in the user's files
  are evaluated by git, so agents decide them in such projects; a `signingSkipped` notice with detail `conditional-include` (M36) says so when a
  commit-making call runs in a non-exempt location and the user's files hold one.
- **H3-D129. `GIT_NO_REPLACE_OBJECTS=1` for every located call of a non-exempt repository** (round 6f). It refutes H3-D92's reason for carrying
  `core.usereplacerefs` as far as the app's commit sites go.
- **H3-D130. Every app `update-ref` is `--no-deref`** (round 6f; revised in 6g). The resolver checks an `update-ref` operand as HEAD's target and
  refuses anything but `HEAD` and a well-formed `refs/…` name (a loose named ref holding `ref:` is refused as `linkBelowRoot`, as in the package).
  **6g:** accepted ref writes that follow a planted symbolic ref: `fetch` into an explicit destination (`restoreBranchFromRemote`), `stash push`
  (`refs/stash`) and `reset --merge HEAD`; none moves a ref to a value the agent could not write itself; the restore can report the wrong branch (stated).
- **H3-D131. HEAD is re-checked right before every porcelain merge, fast-forward and rebase** (round 6f), by `requireExpectedHead`; what remains is
  the known call-apart race. **Superseded in its statement by H3-D143 (6g) and H3-D161 (6h).**
- **H3-D132. A push sends `HEAD` only to the chat's own branch name** (round 6f). `remote.*.pushurl`, `url.*.insteadOf` and `url.*.pushInsteadOf` come
  from the user's files, and from the repository only when the location is exempt. The origin pin is landing 1b. Extended by H3-D145 (6g).
- **H3-D133. Includes inside roots** (round 6f; **revised in 6g**; package half in round 7). As first planned in 6f: the repository config's includes
  are looked at before every read without the profile, and a 30-second bound on such reads makes a timeout the include refusal (M38). **As built
  (6g, the form that stands): no include look.** Inside roots, the user listing and the user-programs probe make git read no repository include: the
  system scope from a listing run in the app's empty folder, the global scope from `--global --includes` in the work tree (so `gitdir:` and
  `onbranch:` are evaluated against the repository), the programs' repository part with `--no-includes`; every probe runs `git --no-pager` (the pager
  setting is read with the repository's includes otherwise). Outside every root nothing changes. Reads without the profile inside roots are bounded
  at 30 seconds; a kill at that bound, when it was the binding bound, is `readTimedOut` (M38; the 6f case `includeNotPlain` is gone). The package
  has the same rule since round 7. **Measured residual (6g facts 6b-M4):** a user `includeIf "onbranch:…"` makes `--global --includes` in the work
  tree open the repository's own FIFO include (bounded by the 30-second kill); only `~/.gitconfig` is read when both global files exist (6b-M3).
- **H3-D134. The in-process repository lock waits at most until the call's one deadline** (round 6f). `HostGitRepositoryLock.acquire(deadline:)` and
  `withLock(until:)` (`fileLockWaitBound`), then `repositoryBusy` (M26, reworded: it may be another copy of Nucleic, such as a release, canary or
  development build). A waiter's continuation is resumed only by whoever removes its entry, exactly once.
- **H3-D135. A peer's Codex rollout may replace a local file only when the local row is a tombstone moved to that very peer** (round 6f).
  Standby placement never replaces; a resume keeps a rollout path only when this transfer placed it (`CodexPlacedRollouts`, limit 64; the
  transfer loads the session row once and passes the offering device id). Extended by H3-D146 (6g), H3-D166 (6h) and H3-D207 (6j).
- **H3-D136. Every recovery item has a way out** (round 6f; revised in 6g and 6h). 6f: an action: Acknowledge, Restore Branch / Release, or Discard
  (a newer-build record with a warning). **6g:** where no action can be safe (the journal folder itself unreadable; an entry that changed after it was
  listed) a text names what the user does (M49a, M49b). **6h:** a rebase left stopped because of an autostash gets End Rebase (H3-D170).
- **H3-D137. A move repairs the worktrees of the project** (round 6f; revised in 6g; **its git-list gate withdrawn by H3-D165 in 6h**). 6f: only worktrees
  git lists (`-z`) AND the app records. **6g (built):** the worktrees a session records whose folder opens with no link below a root and that git
  lists (compared after resolving only links above every root, in the APFS fold); a git list that cannot be read, or a recorded folder that is not
  plain, stops the move before anything is copied (M46a, M46b); the repair writes only into the recorded folder (held, walked from `/`) and the admin
  entry inside the moved tree; both copies are removed only by the identity taken when the move began (the original) or right after the copy (the new
  copy), through descriptors. Honest loss: a worktree the user made by hand inside a project is no longer repaired by a move.
- **H3-D138. Darwin git children start with `POSIX_SPAWN_CLOEXEC_DEFAULT`** (round 6f), the git and `xcrun` lookups are single-flight and read on their
  own thread. **Extended in integration 6a (product correction P3):** every child starts with the default action for SIGTERM, SIGINT and the like
  (`POSIX_SPAWN_SETSIGDEF`) and an empty signal mask (`SETSIGMASK`), because a runner child had inherited an ignored SIGTERM (`nucleicd` and the test host
  ignore it) and a dead `git fetch` waited 600 seconds on its `upload-pack` (finding S-T, older than the round). The package copy is H3-D153.
- **H3-D139. The LFS walk runs for `merge-tree`, `archive` and any `read-tree` with `-u` in any spelling, and whenever any user filter driver is
  defined** (round 6f). Extended by H3-D148 (6g).
- **H3-D140. Container restart sources** (round 6f; revised in the package's round 7). The per-session home goes to landing 1b; lease checkouts and
  nested roots to the package, and then (round 7 revision) to H2: the candidate rule is to record each mount source's identity at the first start and
  refuse the in-place restart when one changed. Not built in landing 1.
- **H3-D141. A set-up removes only the folder its own creation made** (round 6f; revised in 6g). 6f: set-up leftovers are removed only through
  descriptors of the walked parent, never by path. **6g (built):** by the identity of that creation (or the set-up's return); never after a thrown
  set-up; a kept folder is said (M47). Round 6f's helper is `removeSetupLeftover` (`nonisolated static`, internal so tests can stage a swapped
  parent); 6h runs it off the main actor (`removeSetupLeftoverOffMainActor`).

*Round 6g (plan of 2026-11-19; built and proved 2026-11-20, integration 6b).*

- **H3-D142. Every git command an app text advises starts with `git --no-pager -c core.hooksPath=/dev/null -c core.fsmonitor=false`** (round 6g;
  plus `--no-ext-diff --no-textconv` for a diff, `--no-deref` for `update-ref`); no text advises a command that checks files out or compares work-tree
  files; advice for the agent names no command; a text that sends the user to the terminal without a command carried M50. **SUPERSEDED by H3-D159 (6h):
  M50 is deleted.**
- **H3-D143. After every porcelain merge, fast-forward and rebase the app runs, HEAD and the expected branch are read again** (round 6g). Success only
  when the expected branch holds the result; otherwise M17c, `HostGitUnexpectedHead(afterCall:)`, and attention in the journal for journaled operations;
  nothing is undone. Inside a checked-index wrapper the pre-check runs after the wrapper's lock. Its statement is **revised by H3-D161 (6h)**
  and again by H3-D182 (6i).
- **H3-D144. A move whose row a concurrent whole-row save put back is set to the new location again** (round 6g): the two location columns only
  (`ProjectLocationUpdate`: `.changed`, `.rowMissing`, `.rowElsewhere`, one conditional `UPDATE` in GRDB), and the move is completed; M44 only when
  that cannot be confirmed. The sessions are never rolled back. Refined by H3-D165 (6h).
- **H3-D145. Non-exempt profiles carry only the first `remote.<n>.url` of the repository's own files** (round 6g; restated in 6h). `lfs.pushurl` and
  `remote.<n>.lfspushurl` come from the user's files only (and from the repository when exempt). The repository's choice of `url`,
  `branch.<b>.remote`, `remote.pushDefault`, `lfs.url`, `remote.<n>.lfsurl` and the work tree's `.lfsconfig` (`lfs.url`, `lfs.pushurl`) still choose where
  git-lfs pushes when the user's files name no push address: that is the origin pin, landing 1b. The Remotes card says so (H3-D149, M48).
- **H3-D146. A standby placement replaces an existing Codex rollout only where this process placed that path for that session** (round 6g).
  Extended by H3-D166 (6h) and H3-D207 (6j).
- **H3-D147. `removeTree` checks the top folder's identity on its open descriptor, removes by descriptor, and never enters or removes a folder on
  another device** (round 6g); it opens its top with `O_NONBLOCK` (6h). Extended by H3-D163 (6h).
- **H3-D148. One list of commit-making verbs** (round 6g), `HostGitCommitVerbs`; one `read-tree` rule for "updates the work tree" (`-u` in any
  cluster) and the LFS walk for any `read-tree` with an option; long options matched by prefix where git does.
- **H3-D149. The Remotes card of a non-exempt project says that the repository's own push URLs and URL rewrites are not used** (round 6g; M48).
- **H3-D150. Inside roots, `config.worktree` in the git directory must be absent or a regular file** (round 6g): git reads it at start-up with
  `extensions.worktreeConfig`.

*Package rounds 7 to 9 and the supervisor items that touched the app (rounds 6g and 6h; the package's own plan is `h3-sdk-fix-7-plan.md`; nothing under
`hydrangea/Sources` was edited by app rounds 6i to 6k).* The package's round 7 numbered its decisions H3-D151 to H3-D158; rounds 8 and 9 took no new number
(their writers cite H3-D133, H3-D153, H3-D168 and H3-D169 as the rules they bring to the package; no other number was found in the notes).

- **H3-D151. A Linux lane root's volume folds letter case unless its `statfs` type is a known case-sensitive one** (package, round 7): ext2/3/4, xfs, btrfs,
  tmpfs, ramfs, overlayfs, f2fs, and then only the per-directory casefold flag makes it fold; an unknown type, a failing or missing `fstatfs`, or another
  architecture folds. Darwin keeps `fpathconf(_PC_CASE_SENSITIVE)`. The answer is per lane root (a nested mount, a per-subdirectory flag and XFS
  ascii-ci are stated residuals).
- **H3-D152. `config` reads stay inert in the package** (round 7): `--no-includes`, `--no-pager`, bounded; a read asking for `--includes` runs under
  the profile and `prepare` refuses an inert one. The only callers (`repoShape`) use the values as one boolean.
- **H3-D153. Every child the package's runner starts starts with the default action for SIGTERM, SIGINT, SIGHUP, SIGQUIT and SIGPIPE, an empty signal
  mask and its own process group, and on Darwin with no descriptor but its three stdio streams** (package, round 7; the app's twin is H3-D138 with
  integration 6a's P3).
- **H3-D154. The package's `init` runs in a descriptor of the folder it checked** (`addfchdir`), never in a path resolved again at spawn time (round 7).
- **H3-D155. No package call reads a repository's grafts** (round 7): profiled calls see `S/info`; inert calls walk no history; a planted `shallow` can only
  make a follower park. No refusal added.
- **H3-D156. The package runs no `clone`, and its `init` only in a folder its caller created and owns** (round 7): the app's materialization staging; no
  staging twin while that holds.
- **H3-D157. One byte rule (`HydrangeaRemoteURLBytes`) decides which scheme URLs may be taken apart for peers** (round 7): the normalised remote and the
  published clone URL both refuse a password holding `/`, `?` or `#`, and an `@` in the path. The app's `normalizedRemote` follows the package's rule
  (6f and 6h, writer 5).
- **H3-D158. A remote whose name starts with `-` is never carried into a profile, from any source** (package round 7; the app followed in 6g by
  `ProfileBuilder.isDroppedDashNamedRemote`, which also filters the user's system and global files; a remote's `promisor` and `partialclonefilter` are NOT
  dropped, so their hard guard still refuses the profile). 6h (Y6g-11) applied it to the exempt filter too.

*Round 6h (plan of 2026-11-20; written 2026-11-20 to 2026-11-23, integration 6c done 2026-11-23, merged into `dev` 2026-11-24).*

- **H3-D159. No text Nucleic shows for a repository inside an agent-writable root holds a git or git-lfs command for the user, a shell command, or the
  advice to do something from a terminal** (round 6h; replaces H3-D142). Each such text names one way out, in this order: an app action that runs through
  the hardened runner after its checks; the agent of one of the project's chats, in its sandbox (the only place a text may show a git command, always
  right after the fixed words "to run this in its sandbox: " and followed by "In its sandbox the repository is the agent's own, so nothing on your Mac is at
  stake."); Finder steps on one named item. Where none exists the text says what Nucleic cannot do and what is safe instead. One form for every location
  (refusal texts carry no location). Texts addressed to the agent itself (system prompts, `updateConflictNotice`, the summary prompt) are not user advice.
  M50 is deleted. The decision which texts know their location is the plan's table "Can a text know whether its repository is inside a root?": the location
  refusals do (every one is raised inside roots only); the other refusals, the banners and the recovery texts use the no-command form for all. Loss: an
  exempt (the user's own) repository gets no copy-and-paste git command in these texts either. Refined by H3-D175 (6i): the agent route and its
  withholding for a project whose chats run on the Mac.
- **H3-D145 (restated in 6h).** See the entry above: the same rule, with the origin pin named as landing 1b's (the Remotes card says so, M48).
- **H3-D160. The resolver's checks before a call refuse a link, FIFO or non-regular file at every path git writes for the forms Nucleic sends**
  (round 6h; corrects 3.5.4's last paragraph). A link swapped in while git runs is written through (lockfiles, reflog appends, `FETCH_HEAD`, message
  files), and part of what is written is agent-chosen (the committer identity carried from the repository, branch names, commit messages): a won race can
  put a line into a file of the user's, which can be code execution through a shell start-up file. **Not closed in landing 1; closed by landing 1b's
  app-owned admin directory.** The after-call check quarantines when the link is still there. Measured in integration 6c (facts MF-1a, MF-1b, MF-9a,
  MF-9b on Apple git 2.54.0): a reflog line is appended to the file a planted link names; `.git/index` a link stays a link after `read-tree`; `rebase
  --quit` through a linked `rebase-merge` empties the folder the link names; `reset --merge` creates the missing target of a linked `logs/refs/stash`.
- **H3-D161. Every porcelain merge, fast-forward and rebase names the commit id the app read** (round 6h; revises H3-D143's statement): the journaled
  source tip, the chat tip, the target tip, the parent commit; never a branch name git resolves again. The check after the call makes sure Nucleic never
  reports something other than what happened; refs are agent-writable, so an agent can always choose what is offered for merging and can forge the target
  ref after a HEAD swap (stated limit). Revised again by H3-D182 (6i).
- **H3-D162. The chat's resync after a ship records nothing in the ship's journal when its after-call check refuses** (round 6h): log and M17c only, so the
  set-aside changes are restored as for any ship. After every integration the store lists the repository's retained and attention records (read-only)
  into the recovery list at once (`refreshGitRecoveryItems`); extended to every promotion by H3-D186 (6i).
- **H3-D163. The descriptor removal walk has no depth limit and holds at most 18 descriptors** (round 6h; extends H3-D147). Folders deeper than 16 levels are
  moved up into the top folder by an exclusive rename to `.nucleic-rm-<UUID>` (three tries on `EEXIST`) and removed by a later pass; the walk goes on past an
  entry it cannot remove and throws the first failure at the end; `EXDEV` stops it only for a folder on another device.
- **H3-D164. The clone's placeholder is mode 0500** (round 6h; revises H3-D124): nothing honest writes into it; the move retries once at 0700 if the kernel
  refuses (`EACCES` or `EPERM`). A reservation that fails says that nothing was downloaded (M54). **BUILT DIFFERENTLY from the plan text** in where the
  record is kept: the placeholder's identity is recorded in a file BESIDE the call folder (`<pid>-<uuid>.placeholder` in staging: JSON of parent, name, device,
  inode; at most 4 KiB, mode 0600, written by descriptor), not inside it, because git clones into the call folder as `.` and the folder itself is renamed onto
  the name to become the clone; the launch sweep removes a dead process's placeholder only while it is that folder and empty, opening the recorded parent with
  `HostGitHeldDirectory.open(walking:)` (any failure keeps everything). The record's write failure is logged (`hostgit.staging.record`) and the clone goes on.
- **H3-D165. A move refuses a destination inside an agent-writable root** (round 6h; revises H3-D137; M55). It creates the destination exclusively and takes
  its identity at creation, so it never removes a folder someone else made; git's worktree list is no longer a gate (the repair finds each recorded worktree's
  entry itself; one it cannot find is skipped and said, M46c); the project's location is written only where the row still names the old place (M44c, M44d
  otherwise); recorded worktrees outside the project are relinked to the original when a move fails after the repair. **The one exception the plan allowed
  (a destination whose parent is exactly the control base) is SUPERSEDED by H3-D179 (6i).**
- **H3-D166. A standby placement registry entry is forgotten when that session is activated or resuscitated on this device** (round 6h; extends H3-D146):
  `CodexStandbyRollouts.forget(session:)`, called from `activateTransferredSession` and `resuscitateSession`.
- **H3-D167. The config replay compares a `remote.<n>.url` change with the repository's config reduced by the first-URL rule** (round 6h): a URL change
  on a multi-URL remote is saved (the other URLs leave `<C>/config`); a `remote` or `config` change the replay cannot keep is reported (M51) instead of
  success. `HostGitAfterCall.firstURLOnly` is set where the record is built.
- **H3-D168. Inert reads inside roots run with `GIT_TRACE2`, `GIT_TRACE2_EVENT` and `GIT_TRACE2_PERF` set to `0`; every located non-exempt call runs with
  `GIT_ADVICE=0`** (round 6h). Measured in integration 6c (MF-3): without them a global file with `trace2.eventTarget` and a repository config that includes a
  FIFO hangs `--global --includes`; with them it returns at once. The package carries the three trace2 keys (round 8) but not `GIT_ADVICE`.
- **H3-D169. Inside roots the resolver refuses `<C>/config` or `<G>/config.worktree` larger than 1 MiB** (round 6h; M37); the probe's output is capped at 8 MiB
  (the capture limit of every read without the profile, H3-D178 in 6i makes the default 64 MiB). The package has the probe cap but not the config bound.
- **H3-D170. A rebase left stopped because of an autostash gets the recovery action End Rebase** (round 6h; revises H3-D136; M52): `rebase --quit` through the
  runner (it stores the autostash) and `symbolic-ref HEAD refs/heads/<branch>`. **BUILT DIFFERENTLY from the plan text in two points** (writer 6): the folder End
  Rebase runs in is the record's SOURCE checkout (the chat's worktree, where the rebase ran), not the target's; and it refuses, before anything runs, a folder
  whose identity differs from the recorded one. Narrowed by H3-D180 (6i) and H3-D195 (6j).
- **H3-D171. "Open in Terminal"** (round 6h; planned "pending owner question 3": not offered for a chat inside an agent-writable root). **BUILT DIFFERENTLY
  from the plan text, by the supervisor's addendum:** the menu item is NOT hidden; a chat whose worktree lies inside an agent-writable root asks first
  (a confirmation, `AppStore.hostGitOpenTerminalWarningTitle`/`Text`), an exempt chat opens at once; the pure function (`OpenInTerminalCaution.needsConfirmation`)
  is `public`, and integration 6c's correction P-a made the store's "is this folder inside a root" check ask both path spellings (`resolvingSymlinksInPath`
  drops `/private`, the roots keep it). The in-app Terminal panel is H3-D174 (6i).
- **H3-D172. Inside roots the rebase state folders hold only real folders and regular files** (round 6h; checked when present); `SQUASH_MSG` is removed
  through a descriptor of the held git folder. Extended by H3-D190, H3-D219 (6j, 6k) with size bounds.

*Round 6i (plan of 2026-11-24; written, compiled and tested 2026-11-24 to 2026-11-25; **not committed, not merged**). Part K's decisions D-K1 to D-K7 keep their ids and are listed under "Rulings and decisions without an H3-D number", below. H3-D173 to H3-D187 as the closure audit of 6i (list (b)) found them built.*

- **H3-D173. Part K is adopted as written, with three additions** (round 6i; S-1; the owner confirmed on 2026-11-24). (1) With host execution off,
  `copy_artifact` keeps its card also in Auto, **also in an Orchestra worker's chat**: a worker's approval card reaches its supervisor's chat (the store routes
  every visible worker approval there), so `CopyArtifactGate.needsCard` has no refusal branch; loss: an unattended fan-out stops on a card until the user
  answers it in the supervisor's chat. (2) A vault inside an agent-writable folder is served only through the Obsidian bridge (`ObsidianDirectFiles.allowed`).
  (3) `AppStore.hostGitIgnoresRepositoryRoutes(root:)` returns `AgentWritableFolders.contains(root)`. Built as written. Switch: `CopyArtifactGate.needsCard`.
- **H3-D174. The in-app Terminal panel starts no shell by itself for a chat whose worktree is inside an agent-writable root** (round 6i; S-2; the owner
  confirmed on 2026-11-24). The pane shows "Start Terminal" (M84) and on the click the warning of "Open in Terminal" (H3-D171); once agreed for that chat the panel
  starts and re-attaches without asking until the app quits (in memory only; a lock-protected agreed set). A chat whose shell already runs (started earlier, or by a
  paired device) is attached without asking. Exempt chats are unchanged. **Paired-device terminals and the remote Build verb are unchanged** (stated limit).
  Built as written; `mustAsk` is also checked in `.task`. Switch: `TerminalStartCaution.needsConfirmation(insideAgentWritableRoot:)`.
- **H3-D175. The sentence after every agent command is M67; a text with an agent route is withheld from a project whose chats run on the Mac** (round 6i; S-7;
  the owner confirmed the withholding on 2026-11-24). Every text that holds an agent route is built as `HostGitRefusal.withAgentRoute(<text>, whatHappened:
  <first sentence>, repositoryHash:)`: for a repository whose project's chats run on the Mac (`sandbox?.enabled != true` and not Nucleic Control) the result is the
  first sentence followed by M68 (no command; the way out is to turn the project's sandbox on); otherwise the whole text. The decision is read from the trust
  snapshot's `hostRunRepositoryHashes` (`HostGitTrustSnapshot.agentsRunOnHost(repositoryHash:)`); a refusal that carries no repository hash gets the sandboxed form.
  **BUILT WIDER than the text:** the host-run set also hashes `fullyResolved(rootPath)/.git` for every project (6i-W0 D1), so the withholding is wider. Refined by
  H3-D188 and H3-D216.
- **H3-D176. The carried patch** (round 6i; S-4). (1) Bytes end to end (`GitRunner.runBytes`, `Data`
  into `applyCarriedPatch`). (2) Before the apply, `git apply --numstat -z` on the held bytes (standard input) lists every path the patch touches; each is walked from
  the HELD worktree descriptor: every leading component must be a real folder on the worktree's device or missing, the last component missing or a regular file;
  anything else refuses the carry with the existing note (the patch is kept, M82 appended). (3) `apply --3way` on the checked index copy. (4) The carry runs BEFORE
  the new chat's agent starts (`createSession(…, startRun: false)`, carry, then `controller.start(prompt:)`). What can still write the folder at that moment (the
  other chats of the same project; for a Control target every Control chat) is the AU-1 class, landing 1b. Marked alternative, not built: plain `git apply`.
  **BUILT DIFFERENTLY:** (2) uses TWO listings (`--numstat -z` and `--numstat -z -R`), because git lists one name per file (measured on git 2.47.3; the plan said one
  listing gives both names of a rename); and part (4) has no test (its proof row depends on Apple git 2.54's `--numstat -z` naming only the new path forward).
  Extended by H3-D193 (the prefix fold), H3-D194 (the input hold), H3-D205. Loss: carried changes that touch a symbolic link are not applied (kept as the patch).
- **H3-D177. Every containment fold rewrites a leading `/System/Volumes/Data/<entry>` (after the APFS fold) to `/<entry>`** when `<entry>` is a firmlinked top-level
  name of the measured `/usr/share/firmlinks` (macOS 27.2): `AppleInternal`, `Applications`, `Library`, `Users`, `Volumes`, `cores`, `opt`, `pkg`, `private`,
  `usr/local`, and the deeper ones `System/Library/Caches`, `System/Library/Assets`, `System/Library/PreinstalledAssets`, `System/Library/AssetsV2`,
  `System/Library/PreinstalledAssetsV2`, `System/Library/Speech`, `System/Library/CoreServices/CoreTypes.bundle/Contents/Library`, `usr/libexec/cups`,
  `usr/share/snmp` (a fixed list in code; a newer macOS adding a firmlink is a stated limit). The fold is the ONE place every containment question passes
  (`HostGitTrustRootIndex.key`, `HostGitTrustWalk.isInsideAny`, the owners' union filter). **BUILT WIDER than the text:** "nothing else uses it" is no longer true:
  the resolver's `folded`/`foldKey`, `HostGitQuarantineSet.folded` and `isConvert` use it too, all on the cautious side. Completed by H3-D208 (a root that is a prefix of
  `/System/Volumes/Data`) and H3-D215 (the host-run hashes).
- **H3-D178. Capture limits** (round 6i; S-5). The default per stream is 64 MiB (`GitRunner.defaultOutputLimit`, package parity); a read without the profile stays at
  8 MiB; `checked`, `runSpliced`, `checkedSpliced` and `runPathspecFile` take `outputLimit`; `runSpliced` applies it to its running total; stderr is decoded once.
  Every site whose honest output can pass 64 MiB passes an explicit limit with its reason (the carry's `diff HEAD --binary` 512 MiB; the chat's diff view 256 MiB).
  A call whose verb class is not `.read` (a write, a hook-firing or network call) that passes its limit is NOT killed: the runner stops keeping output and drains to
  the end (bounded by the call's time limit), runs the after-call steps with git's real status, then throws `outputTooLarge` (`drainsPastLimit`); reads are killed at
  once. `HostGitRefusal.provesNothingWasWritten` is false for `outputTooLarge` and `settingsChangeNotSaved`. Loss: a flooding write runs to its time limit (600 s by default; the owner confirmed it on 2026-11-24, his answer 4). Built as written, with `collect` (the probe, the LFS push step) still killing. **Found in integration 6e (owner note, not a defect of the text):** a
  `clone` OUTSIDE every agent-writable root (the user's ordinary clone) has no location and no set-up target, so a clone that prints more than the cap is killed, not
  drained, and leaves nothing and no M47 (a stated limit, section 10).
- **H3-D179. A convert into Nucleic Control goes through an app-owned staging folder** (round 6i; S-3; replaces the round-6h control-base exception of H3-D165).
  The project is copied into `<dataRoot>/host-git/staging/convert-<uuid>/<name>`, its top folder's metadata taken there, the copied repository's worktree records
  repaired and verified there, then ONE exclusive rename (`HostGitDescriptorFiles.renameExclusive`) from the held staging folder into the HELD control base
  (opened link-free); `EEXIST` writes nothing and removes only the staged copy (M69). A staging folder on another volume than the control base refuses the convert
  before anything is copied (M71). Every other move into an agent-writable folder stays refused (M55), asked with the link-free walk of the destination's PARENT (a
  failed walk counts as inside). Loss: a convert needs room for the copy on the data root's volume, and the two must share a volume. **BUILT DIFFERENTLY in detail:**
  the device check runs before anything is made; `StagedConvert` has an extra `stagingRoot` field; a staged-copy failure shows no M47; the staging root mirror does not
  run `sweepOnce`. Refined by H3-D205, H3-D222.
- **H3-D180. End Rebase acts only in a chat worktree the app's OWN database records** (round 6i; S-7; revises H3-D170). A session whose `worktreePath` equals the item's
  checkout by bytes and whose project's common directory is the item's repository, and whose branch is the record's source branch; at the click it reads
  `rebase-merge/head-name` through the held git folder and requires `refs/heads/<branch>`; a confirmation names the chat and its folder (M72, M73); a record without a
  usable branch refuses before anything runs (M77); each partial outcome has its true text (M75, M76); its row has its own short summary (M79) and its own Acknowledge
  message (M80). **BUILT DIFFERENTLY:** `endRebaseTarget(for:)` is async and reads the database; the project root and the trunk are excluded as targets; the folder compare
  accepts the canonical spelling (**superseded by H3-D195 in 6j**); with no target at the click the view shows `actionFailedText`, not M74. Loss: End Rebase is not offered
  for a rebase stopped in the project's main checkout or in a folder the database does not know.
- **H3-D181. `GitError` describes itself without its argv** (round 6i; S-7): `commandFailed` as "git reported: “<stderr, escaped, at most 300 characters>”", `timedOut` as
  "git didn't finish in time", `spawnFailed` as "git couldn't be started" (M83 family); `debugDescription` keeps the full form for logs. This fixes every `"\(error)"`
  banner that holds a `GitError`. The Remotes card and the branch-deletion text show git's words behind the same label. Banners built from other error types are not git
  texts and stay (a stated limit). Built as written. Extended by H3-D226 (no argv in public logs).
- **H3-D182. The rebase arm lands exactly the tip its after-rebase check confirmed** (round 6i; revises H3-D161). It refuses before the rebase when the chat's branch no
  longer names the journaled `sourceOID`; every id the app reads by name after a check is read as `refs/heads/<name>^{commit}` or passed in. "Signed commit" is posted only
  for a commit the call created. Stated limit: a porcelain rebase leaves its result in an agent-writable ref, so the instant between git's end and the check remains
  (AU-1). **BUILT DIFFERENTLY (wider):** `targetOID` is also read as `refs/heads/…`; the before-rebase refusal reuses the after-call text M17c' (6j replaces it by M91, H3-D196).
- **H3-D183. The app ends a merge only when its own look before the call found no `MERGE_HEAD` and one is there now** (round 6i; Z6h-3): a merge already in progress (the
  agent's own) is never ended by `updateFromParent` or `resyncBranch`. Built as written. The trunk's resync follows the same rule since H3-D225.
- **H3-D184. The base roots (control base, sessions root) are spelled `fullyResolved` and re-derived on every merge** (round 6i; SP-R1): walk fallback, never lexical, so a
  base made after the first merge gets its `realpath` spelling. Built as written (stated limit: S6i-8, below).
- **H3-D185. A move whose teardown reports a container that did not stop stops before the copy** (round 6i; Z6h-4; M70); the move also stops the chats of every project whose
  folder contains the moved project's folder (H3-D206 adds the projects inside it). Built as written; the stop of enclosing projects' chats has no test.
- **H3-D186. After every integration AND every promotion the store lists the repository's records** (round 6i; T6h-11, T6h-15): an item of kind `.stashRetained` or
  `.needsDecision` (not `endsRebase`, not deferred, not unreadable) whose id is absent from the fresh listing leaves the list. **BUILT DIFFERENTLY:** a repository without a
  journal folder removes nothing; items carry a new `isDeferred` flag.
- **H3-D187. The staging, index-copy and journal folder checks ask the lexical AND the `realpath` spelling** (round 6i; SP-S16). Built as written.

*Round 6j (plan of 2026-11-25; written, compiled (`h3-6j-compiled`) and tested (`h3-6j-suites`, `6af431da0b`) 2026-11-25; **not committed, not merged**). H3-D188 to H3-D213 as the closure audit of 6j (list 1b) found them built. Each answers a finding of the eight reviews of 6i or of its closure audit; the finding ids are the plan's.*

- **H3-D188. A refusal raised before any repository is known carries a route key** (round 6j; S6i-1). The resolver's failures, the index guard's and the worktree manager's carry,
  in the existing `repositoryHash` slot, `HostGitRefusal.routeKey(forWorkTree: cwd)`: `outsideAgentFoldersRouteKey` when `!AgentWritableFolders.contains(cwd)` (a folder no sandbox
  mounts, so no agent "in its sandbox" can act there), else nil (the sandboxed form). `agentsRunOnHost(repositoryHash:)` answers true for that key; the banner path asks
  `routeKey(forWorkTree: notice.workTree)`. Switch: `HostGitRefusal.routeKey(forWorkTree:)`. **BUILT with the second banner path (`HostGitNotices.swift`) and four more pointer
  sites than the plan counted.** Its text consequence changed in round 6k: H3-D216 (the key shows M96, not M68).
- **H3-D189. A text not built through `withAgentRoute` never says the agent acts "in its sandbox"** (round 6j; T6i-1): the clause is dropped (a wording rule; no switch). New tests forbid
  "sandbox" in every non-route text of the corpus except M67, M68, M84 and the Settings captions. **BUILT DIFFERENTLY: applied without exceptions at the 19 sites of the plan and 4 more**
  (the supervisor accepted).
- **H3-D190. `inspect` bounds files by `lstat`** (round 6j; Y6i-1; measured facts2 B(1)): `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `REBASE_HEAD`, `ORIG_HEAD`, `AUTO_MERGE` and `MERGE_HEAD` at
  `looseRefLimit` (4096; an octopus `MERGE_HEAD` of 99 parents fits); `FETCH_HEAD` at `reflogLimit` (64 MiB); `<G>/logs/HEAD` at `headReflogLimit = 16 << 20` (a line-less 16 MiB file costs `status` about 3.3 s, measured; 64 MiB about
  48 s). Refusal `.unreadableState` (M37, M37'). Loss: a repository with a HEAD reflog over 16 MiB is refused until its history is expired (owner's answer 2, 2026-11-25). Stated: a line-less
  HEAD reflog under the bound still costs seconds. Extended by H3-D219 (6k), which moves `MERGE_HEAD` to 64 MiB.
- **H3-D191. The refs walk's SIZE limit skips an entry whose name starts with `.` or ends with `.lock`** (round 6j; Y6i-3; measured: git ignores dot-names in refs); its KIND check is unchanged.
- **H3-D192. `worktree add` with a second operand that starts with `-` is refused whatever options precede it** (round 6j; Y6i-4; measured: `-b nb`, `--detach --no-detach`,
  `--orphan --no-orphan` all let git rename the current branch). `--no-detach` and `--no-orphan` clear `namesNoDerivedBranch`. **Supersedes the 6i-W1 writer's deviation D4** (abbreviations of
  `--detach` and `--orphan` suppress only the new check); two 6i test expectations were inverted. Built as written.
- **H3-D193. The carried patch is refused when the fold of one listed path equals the fold of a LEADING PART of another** (round 6j; A6i-2, **HIGH by measurement**, facts2 §A on Apple git 2.54.0:
  `git apply --3way` and `--index` write OUTSIDE the work tree, with no race, when the patch itself creates a link and a file behind a name APFS folds together). Whole components, forward and
  `-R` listings, `HostPathBytes.apfsFoldKey` (so under any spelling APFS treats as one, whatever `core.ignorecase` and `core.precomposeunicode` say), reason `prefix`, the existing note and M82;
  pure, no system call, before any git write; duplicates removed by bytes. Switch: `AppStore.CarriedPatchPaths.writesBelowAnotherPath(_:)`. Loss (owner's answer 1): a carried change that turns a
  path into a folder (or a link into a folder) in one patch is not applied (kept as the patch file); added by 6k: on a case-sensitive volume a patch touching both `README` and `readme/x`.
  Built as written (a per-component fold; proper leading parts). **Its fold was made complete by H3-D214 (6k) and its dangerous case is to be made independent of Unicode tables by H3-D227
  (6l, NOT built).**
- **H3-D194. The new chat's controller HOLDS input from `createSession(…, startRun: false)` to the carried prompt's `start`** (round 6j; A6i-1): `sendInput` queues it as during a running turn;
  `start(prompt:)` clears the hold; with an empty carried prompt no hold is set. Switch: `SessionController.holdInputUntilStart()`. **BUILT DIFFERENTLY:** the hold is set after `createSession` returns,
  not in `onRegistered` (the plan's fallback), and the reveal is deferred; released by every `start` call by H3-D223 (6k).
- **H3-D195. End Rebase runs git in, and checks, the SESSION's recorded `worktreePath` (bytes), never the record's folder** (round 6j; Z6i-1; replaces 6i-W4's D3 and so narrows H3-D180):
  `endRebaseTarget(of:sessions:projects:)` returns `folder: path`; the canonical compare stays only as a way to FIND the session; the identity check, `stoppedRebaseBranch` and both git calls use the returned
  folder; the static runs in `Task.detached`. A link at the session's path is then refused by the runner's link-free walk (measured: the first `rev-parse` refuses with `pointer-mismatch`, nothing
  spawned). Switch: `folder: path` in the return.
- **H3-D196. The refusal BEFORE the rebase (chat branch ≠ `sourceOID`) leaves the record `.integrating` and throws `HostGitChatBranchMoved` (M91)** (round 6j; Z6i-3, T6i-4): the outer `catch`
  settles it (`head == before` → rolled back, the target's set-aside changes restored, nothing blocked). Replaces the reuse of M17c' that H3-D182 built. Built as written.
- **H3-D197. The pre-land hook's time limit holds** (round 6j; Z6i-2): on `.timedOut` the hook is terminated BEFORE the drains are awaited; each drain polls its descriptor and stops at a deadline (2 s
  after the hook exited or was terminated, `prelandDrainGraceSeconds`), so a background child that keeps the pipe open cannot hold `land`. Stated: that child keeps running. **BUILT DIFFERENTLY
  (minor):** the deadline Task starts after the outcome; `.spawnFailed` stops the drains at once; an extra DEBUG grace seam. The mechanism was found wrong by the review (RJ2-1: `aSilentSlowHookTimesOut`
  timed out after 301 s) and is **refined by H3-D217 (6k)**.
- **H3-D198. `copy_artifact`'s copy clones first on Darwin** (round 6j; K1-2; measured facts2 C(2): `fclonefileat` with flags 0 FOLLOWS a dangling link at the destination name):
  `fclonefileat(source.descriptor, folder.descriptor, temp, CLONE_NOFOLLOW)` (never flags 0), then `fstat` (truncate to `byteCount` if larger), `fchmod`, `fsync` and the same exclusive rename; on
  `ENOTSUP`, `EXDEV` or `EPERM`-class failures the loop copies, skipping holes (`SEEK_DATA`/`SEEK_HOLE`) and `ftruncate`-ing to `byteCount`. Linux: the loop. Switch: `HeldFolderFiles.clonesFirst`.
  **BUILT DIFFERENTLY:** `ENOENT` also falls to the loop; a clone larger than `byteCount` is discarded and the loop runs (the plan truncated); one `create`, no `install` helper. Completed by H3-D218.
- **H3-D199. The exclusive rename in `HeldFolderFiles.create` falls back on `ENOTSUP`/`EINVAL`** (round 6j; K1-5; measured: ENOTSUP on exFAT/FAT) to `fstatat(folder, name, AT_SYMLINK_NOFOLLOW) == ENOENT`
  then `renameat`; a race only replaces an entry the agent planted in its own folder (`renameat` replaces a link, never writes through it). Built as written; the window is a stated limit.
- **H3-D200. A host file opened by following links is `stat`ed first and opened only if `S_IFREG`** (round 6j; K1-3, F-1, F-2); after an `O_NONBLOCK` open its identity must equal the `stat`'s. One public
  reader for the app target, `HostFileReads.readRegularFile(atPath:limit:)`, serves the editor and the transfer probe (plus `isTooLarge`). A rule; no switch. Built as written.
- **H3-D201. The Build/Run confirmation** (round 6j; K2-1, T6i-3, K2-2): Cancel is the Return default; the click captures `(command, cwd)` and the console runs in that `cwd`; the message shows
  `command.command` (bounded data). The detector offers no make target or npm script whose name holds a byte outside `[A-Za-z0-9._:/+@-]` (`BuildRunDetector.isOfferableName(_:)`). Loss: such a target has
  no button (run it in a terminal of your own). Built as written. Extended by H3-D224.
- **H3-D202. `HostWriteTexts.boundedData(_:limit:)` flattens newlines and tabs, then escapes** as `GitRecoveryText.escaped(_:limit:)` does (control, format, private-use and unassigned scalars →
  `\u{XXXX}`) (round 6j; T6i-2). Built as written (cut at `limit − 1` after a whole-text escape).
- **H3-D203. M81' is true for every raiser** (round 6j; T6i-5): a text change only (the LFS push step and the probe keep the kill).
- **H3-D204. M51'' covers a partial save and gives a way** (round 6j; Y6i-5, T6i-13): a text change only (`contradicted > 0 → lost` stays).
- **H3-D205. The staged convert takes the top folder's metadata in two steps** (round 6j; A6i-6): ACL and extended attributes onto the staged top folder BEFORE the rename (`copyfile(…,
  COPYFILE_ACL | COPYFILE_XATTR)`, app-owned staging), mode, flags and dates AFTER the rename through the copy's descriptor opened before it (`fchmod`, `fchflags` (Darwin), `futimes`); never by path in the
  control base. Switch: `copyContents(from:into:takingTopMetadata:)`. **BUILT DIFFERENTLY (minor):** one `TopMetadata?` field; `futimens`; the order dates → mode → flags. Refined by H3-D222.
- **H3-D206. A move also stops the chats of every project whose root lies INSIDE the moved folder** (round 6j; A6i-4): the second `evaluate` in the loop. Built as written.
- **H3-D207. `CodexStandbyRollouts.release(session:)`** (round 6j; A6i-5; extends H3-D146 and H3-D166) removes the session from `takenOver` when this Mac hands the session away, so standby
  placements work again once the session has left; a placement begun before the takeover that records after the hand-away is stale until the next lane change (stated limit). Built as written.
- **H3-D208. The root index (and `isInsideAny`) also holds `/<entry>` for every root whose folded key is, by whole components, a prefix of `/system/volumes/data/<entry>`** (round 6j; S6i-2; completes
  H3-D177): root `/System/Volumes/Data` and root `/System` give the 19 entries. Switch: `HostPathBytes.firmlinkAliases(ofRootKey:)`. Built as written.
- **H3-D209. `apfsFoldKey` maps nine Greek scalars** (round 6j; S6i-3; measured facts2 D(M-f2)): U+03C2 → U+03C3, U+03D0 → U+03B2, U+03D1 → U+03B8, U+03D5 → U+03C6, U+03D6 → U+03C0,
  U+03F0 → U+03BA, U+03F1 → U+03C1, U+03F5 → U+03B5, U+0345 → U+03B9 (after NFD) (`HostPathBytes.caseFoldOnly(_:)`). *The 6j text said that the dotless ı (U+0131) stays apart (measured: two
  entries).* **Superseded in its fold rule by H3-D214 (6k): the nine entries are the second step of a fuller fold, and ı is merged with i; that merge is UNDER REVISION IN ROUND 6l.**
- **H3-D210. In discard mode a streaming drain checks `abort.hasFired` before every `continue`** (round 6j; X6i-2). Built as written.
- **H3-D211. `landed()`: an over-limit `%B` read is "not this squash"** (round 6j; Z6i-5): false from the `catch`. Built as written.
- **H3-D212. Review T's wording defaults** (round 6j; W-2, W-3, W-5; owner's answer 3): M75 and M76 joined as M76b; the Terminal panel's dialog title M95; M79's branch bounded at 60 characters. W-1 and W-4
  kept. **BUILT DIFFERENTLY (W-5):** the M79 row's test bound is `< 330`, not `< 300`.
- **H3-D213. `GitOperationSafety.probe` reads `symbolic-ref --quiet HEAD`** (round 6j; P-3, a real defect found by integration 6d: a tag named like the branch blocked a promotion): `headBranch` is the part after
  `refs/heads/` by bytes, or the full name when HEAD names another ref (fails closed); the helper is `branchName(fromSymbolicRef:)`. Built as written (the test-side `checkout --detach` workaround was removed).

*Round 6k (plan of 2026-11-25; written, compiled (`h3-6k-compiled`, `71679d39a7`, zero compile fixes) and tested (`h3-6k-suites`, `a6b783ccc3`) 2026-11-26; **not committed, not merged**). H3-D214 to H3-D226 as the closure audit of 6k (list 1b) found them built.*

- **H3-D214. The app's one model of how the disk folds names does FULL case folding, and `HostPathBytes.apfsFoldKey` itself changes** (round 6k; RJ3-1 **HIGH**, RJ5-5; measured F3-A: twelve pairs APFS treats as one name that
  the 6j fold kept apart, among them µ/μ, Μ/µ, U+1C80/в, U+1C88/U+A64B, ß/ss, ẞ/ss, ﬀ/ff, ﬁ/fi, ﬆ/st, ŉ/ʼn, և/եւ; each opened the same hole as H3-D193's). **Rule, per scalar of the name's canonical decomposition:**
  (1) ASCII and U+017F/U+212A by the unchanged fast path; (2) the explicit table `caseFoldOnly(_:)`: H3-D209's nine Greek entries plus U+00B5 → U+03BC and U+1C80 to U+1C88 (nine Cyrillic entries);
  (3) else the FULL mapping (lowercase, then uppercase, then lowercase, by Swift's per-scalar `properties`, no ICU and no locale); if a scalar took step (3) and changed, the collected text is decomposed once more
  before its bytes form the key; ASCII-only names cost what they cost before. It keeps apart, as APFS does, the ignorables (ZWNJ, ZWSP, BOM, soft hyphen) and I/İ; **it merges what APFS keeps apart: dotless ı
  (U+0131) with i.** That is the safe side everywhere the fold is used (carried patch, containment, the resolver's found-inside set, the owners' union filter, the exempt filter, the quarantine key, `ProjectCloner.compare`,
  the convert test of `AppStore`, `isInsideAdministrativeDirectory`, the trunk's submodule spec, the scratch container's `walkedTail`): more "inside", more "not exempt", more "quarantined", more "is Control"
  (all fail-safe). No fold key is persisted. Switch: the body of `apfsFoldKey` (step 3). **Under revision in round 6l: the dotless-ı merge (the plan names the over-merge a loss; review RK-1 found that it lets a
  user's own folder spelled with ı count as Nucleic Control, which Delete Project can then remove) is to be reversed so that U+0131 stays itself, with the two Todhri decompositions added (below, and the placeholder).**
  Measured after the round (facts F4, 2026-11-26): the kernel's folding tables and Swift's case mappings are both Unicode 17.0 (no case-folding skew in 3,721 table pairs, 7,539 mark-order pairs and 1,959 single-scalar
  collisions), **with two exceptions that the 6k code does NOT close: U+105C9 and (U+105D2 U+0307), and U+105E4 and (U+105DA U+0307) (Todhri letters; Foundation's decomposition is older than the kernel's), through
  which `git apply --3way` and `--index` write OUTSIDE the work tree in both directions.** Review RK-1 had called RJ3-1 closed except for version-skew and step-order pairs still to be measured; the measurement found these two, so on the code as tested RJ3-1 and A6i-2 are closed except for them, and H3-D227 (6l, not built) addresses them.
- **H3-D215. The host-run hashes of a project are taken over each spelling `build` already hashes AND that spelling's firmlink twin** (round 6k; RJ5-2): `HostPathBytes.firmlinkTwin(_:)` gives, for an absolute path whose
  first three components fold to `system`, `volumes`, `data` followed by a firmlinked entry, the path without them; for a path that starts with a firmlinked entry, `/System/Volumes/Data` plus the path; else nil; the
  twin keeps the given bytes (the runner hashes raw bytes). `repositoryHash` itself is NOT re-keyed. Switch: the one `flatMap` in `build`. Loss: none (a hash more withholds a route more). Built as written.
- **H3-D216. A refusal that carries the route key shows its first sentence and M96** (round 6k; RJ5-1, RJ1-5): no project state is claimed; a host-run project's hash keeps M68. Switch: `withAgentRoute`.
  Inverts 6j's expectation `aHostRunProjectsMovedWorktreeGetsNoCommand` (M68 → M96), so **the 6j limit "a host-run project's moved worktree gets M68" is no longer true.** Built as written (M96 verbatim).
- **H3-D217. The pre-land hook's exit and its time limit are raced without a task group** (round 6k; RJ2-1, RJ2-6, RJ2-8; refines H3-D197): a lock-guarded latch (`PrelandExitLatch`) is signalled by `terminationHandler`;
  `wait(upTo:)` resumes at the exit or at the deadline, once per waiter. On the time-out: `terminate()` (SIGTERM) while the process runs, wait up to `prelandKillGraceSeconds` (2 s), then `kill(pid, SIGKILL)`, wait the
  same grace for the reap, then the drains' grace. Texts unchanged. Stated: Foundation's `Process` was not known to start the hook in its own process group, so a foreground program of the hook that did not `exec` may
  outlive the kill of the shell. **BUILT DIFFERENTLY in one point (6k-W1's decision, not in the plan): a cancelled caller is no longer woken early** (the hook ends at its exit or at its limit plus two graces); the
  deadline is clamped to 10^6 s. **Facts F4 (2026-11-26) say a Foundation `Process` child IS its own process group (pgid = pid), so the hook can be killed by GROUP; round 6l does it (placeholder).**
- **H3-D218. `copy_artifact` does not clone a source whose `st_flags` hold a lock bit** (round 6k; RJ4-1, measured F3-B1): `UF_IMMUTABLE` (0x2), `UF_APPEND` (0x4), `UF_NOUNLINK` (0x10), `SF_IMMUTABLE` (0x20000),
  `SF_APPEND` (0x40000) or `SF_NOUNLINK` (0x100000); such a source takes the copy loop, which makes a plain file (no flag), so the copy in the agent's folder is one the agent can delete (a clone would have kept the lock).
  Backstops, by descriptor: a clone found carrying one of the bits (the user locked the source between the check and the clone) gets `fchflags(fd, 0)` and is discarded; and `create`'s clean-up clears those bits
  before it closes a descriptor whose file it is about to unlink. Switch: `cloneRefusingFlags`. Loss: a locked source's copy takes the loop's time. **BUILT DIFFERENTLY (small):** an `fstat` failure on the source also
  means "no clone"; a locked clone whose unlink fails (not `ENOENT`) throws `.failed(errno)`. **The post-clone backstop has no failing test** (stated limit); review RK-3 asks that the backstop clear only the lock bits
  (`st_flags & ~mask`), which round 6l does (placeholder).
- **H3-D219. The size-bound table of `inspect` is extended** (round 6k; RJ1-1, RJ1-3, RJ1-8; older class of H3-D190): each named file must be a regular file or absent (another kind is `linkBelowRoot`), and over its bound is
  `unreadableState` (M37'). In `G`: `sequencer/todo`, `rebase-merge/git-rebase-todo` and `rebase-merge/done` at 64 MiB (an honest todo line is 100 to 300 bytes, so 64 MiB is at least 200,000 commits), `BISECT_START`,
  `rebase-merge/head-name`, `rebase-merge/onto`, `rebase-apply/head-name` and `rebase-apply/onto` at 4096. In `C`: `HEAD` when the location is a linked worktree (4096), `info/grafts` at 1 MiB
  (`HostGitReadRepository.repositoryConfigLimit`). The stash's reflog `logs/refs/stash` at `headReflogLimit` (16 MiB); `MERGE_HEAD` moves from the 4096 list to 64 MiB beside `FETCH_HEAD` (git reads its first line only,
  measured; a SHA-256 octopus of 64 or more heads exceeds 4096). For the verbs that read other worktrees' admin files (`updatesOtherRefs`, `readsEveryAdminDirectory`, inside a root): every entry of `<C>/worktrees` must be a
  real directory (another kind is `linkBelowRoot`), at most `worktreeEntryLimit` entries, and in each `HEAD` and `gitdir` at 4096 and `locked` at 1 MiB. Not in the after-call comparison (`limitingSizes: false`).
  Losses (owner's answer, 2026-11-25): a rebase or cherry-pick list over 64 MiB, a `grafts` file over 1 MiB, a lock reason over 1 MiB and a stash history over 16 MiB are refused with M37'. **BUILT DIFFERENTLY:**
  a regular file directly in `<C>/worktrees` is skipped (the plan: `linkBelowRoot`); a shared `stateFileRefusal`; entries are looked at by `openat`/`fstatat` on the raw `d_name` bytes. **The table is not a completeness
  proof** (the supervisor's ruling, 2026-11-26): review RK-2 found sibling worktrees' `rebase-merge/update-refs`, `head-name` and `onto`, and the main worktree's `orig-head`, `autostash` and `rebase-apply` files read
  whole by other verbs; round 6l extends the table (placeholder); the class goes away only with landing 1b.
- **H3-D220. M37 becomes M37'** (round 6k; RJ1-4): it says what Nucleic could not read or found too large, where to look (Shift-Command-Period shows hidden files in Finder), and that a `FETCH_HEAD` file there can be deleted.
  The `FETCH_HEAD` bound applies to every verb (the resolver's `accept` does not know the call; a stated limit). Built as written (the modifier order was corrected in integration 6f).
- **H3-D221. `endRebaseFailureText` bounds its reason** (round 6k; RJ5-3): 300 code points when it is git's own stderr (`GitError.commandFailed`), 2000 for the app's own refusals. Built as written.
- **H3-D222. A convert's metadata and a failed move's copy** (round 6k; RJ3-4, measured F3-C). (a) The top-folder metadata re-applies only the user-settable flags (`flags & 0x0000_FFFF`). (b) When a move or convert
  fails after its copy exists, the removal of the new copy first opens the copy's top folder by descriptor (held parent, `O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK`, identity equal to the expected one), clears its
  `UF_IMMUTABLE`/`UF_APPEND` bits and adds `u+rwx`, then removes as before; the ORIGINAL is never unlocked (its removal after a successful move still fails on a locked original, M88). Switch: `clearingTopLocks` (passed
  `true` by `removeNewCopy` only). Built as written. A deny ACL or a locked inner item still keeps a failed move's copy (a stated limit).
- **H3-D223. The input hold of a carried chat is released by every call of `start(prompt:)`** (round 6k; RJ3-2): also one that returns at its guard (a turn already running or being prepared, or an engine switch); the queued
  input is then delivered by the running turn's `finishRun`, or starts the next turn. Built as written. Residual stated.
- **H3-D224. A make target or npm script whose name starts with `-` is not offered by Build/Run** (round 6k; RJ4-6; extends H3-D201): inverts 6j's row `-x` of the name test. Built as written.
- **H3-D225. The trunk's resync ends a merge after its own failed merge only when the look before it was KNOWN clean** (round 6k; RJ2-3): identity read, no `mergeHeadUnreadable` blocker, no `MERGE_HEAD`
  (`NvrsionTrunk.mayEndMerge(after:)`). Built as written.
- **H3-D226. A log line with `privacy: .public` carries an error's description, never `String(reflecting:)`** (round 6k; P-log, RJ2-5, CA6j-2): `"\(error)"` or `String(describing:)` (no git command line since H3-D181).
  **Done by integration 6e (A2) before the round, at the four recovery-list lines and `WorktreeManager`'s `why=` line.** T6i-11's wish to log the argument list is withdrawn; the move's opt-in `MoveLog` file (not an
  `os.Logger` line) keeps `String(reflecting:)`.


*Rulings and decisions without an H3-D number.* The notes record these as the supervisor's rulings, the owner's answers, or as ids local to one plan. They are kept here, as the
numbered decisions are, for the owner to overturn; where a numbered decision carries one of them, the number is given.

**Part K of round 6i (the app's own file operations in agent-writable folders; plan `h3-6i-partk-plan.md`, 2026-11-20; ids D-K1 to D-K7 "adopted as written" by H3-D173).**
Part K never listed them in one place; they are defined inline in its plan. Writers K-W0 to K-W3 (K-W4 was dissolved into K-W3 and 6i-W2).
- **D-K1.** A chat working folder, or its `.nucleic`, that is not a plain folder is refused: M59 to the agent (the copy), M62 to the user (attachments).
- **D-K2.** `CopyArtifactGate.needsCard`: a sandboxed run (`run.container != nil`) without host execution always gets the card, also in Auto; the card shows the real
  paths; the Settings and project captions say so (M65, M66).
- **D-K3.** `BuildRunCaution.needsConfirmation(workingDirectory:)` is decided at every click; the warning is M56 to M58; the remote `buildRun` verb stays unchanged (a stated
  limit).
- **D-K4.** The Control container's mount of the whole sessions folder is unchanged by part K (a stated limit; the storage landing).
- **D-K5.** HW-S5, S6 and S8 (chat and project deletes by path) stay out of the round: they need four `AppStore.swift` regions; the storage landing takes them with S7 (the
  storage sweep's recursive delete).
- **D-K6.** HW-S4 (`HydrangeaNodeLanes.discardParkedEdit`, in the package) goes to the package's next round; part K edits nothing under `hydrangea/`; the flag
  `nucleic.convergence.implicitLocks` stays `false`.
- **D-K7.** One spelling question everywhere: `AgentWritableFolders.contains` (asks every spelling; an `EACCES` `lstat`, or a `realpath` that gives non-UTF-8, counts as inside).

**The owner's answers of 2026-11-24 (round 6i's six planned defaults, all confirmed).** (1) `copy_artifact` shows its card also in Auto when host execution is off (H3-D173);
(2) Build/Run and the Terminal panel ask first in agent-writable folders (H3-D174, D-K3); (3) texts for a project whose chats run on the Mac withhold the git command (H3-D175);
(4) a flooding git write runs to its time limit (H3-D178); (5) the Control container's sessions mount is narrowed in the storage landing, not in 6i; (6) the remote Build verb and
remote terminals are unchanged in 6i and refused in a later small round. (7) Landing 1b: decide after 6i, with a one-page comparison (`h3-1b-comparison.md`, written 2026-11-26).
(8) The CI home of `nucleicd`'s build is the owner's open decision: `runner-image.yml` fires only on pushes to the GitHub repository (last push 2026-08-04, last success 2026-07-30)
and no Gitea workflow builds `nucleicd`.

**The owner's answers of 2026-11-25 (round 6j; all the planned defaults).** (1) H3-D193 refuses a carried patch by name (the robust form); (2) the HEAD reflog bound is 16 MiB (H3-D190);
(3) the wording defaults: M75 and M76 joined (M76b), the Terminal panel's dialog title M95, M79's branch bounded at 60 characters, review T's W-1 and W-4 kept (H3-D212);
(4) **the round's commit restores `Package.resolved` of `5e904feae9`** (the Sparkle pin; `dev` has since moved: the question is re-checked at commit time). **Second ask, round 6k, the same
day:** the wording defaults (M90' "the folder of one of this project's chats", M57'' "outside any sandbox", review T's W6-1, -2, -3, -6 kept, M96, M37', M16'' and M8b' as planned) and the
H3-D219 bounds (todo 64 MiB, grafts and lock reason 1 MiB, stash reflog 16 MiB, small files 4096).

**The supervisor's rulings.**
- **Round 6d (before integration 5a of 2026-11-19; the notes give no hour):** (1) reftable repositories INSIDE agent-writable roots are refused in landing 1 (never carried; race-free; precedent: alternates; revisited in 1b), an honest
  loss; (2) `rerere.enabled=false` is pinned under the profile (a21), an honest loss: recorded resolutions are neither used nor recorded by app-run merges; (3) a `MERGE_AUTOSTASH` or
  rebase autostash that is present refuses the merge, commit and rebase forms, recovery does not abort automatically and posts a notice; (4) `finalize`, `finalizeForShip`, `commitStaged`,
  the promotion commits and the squash commit go by plumbing (`HostGitPlumbingCommit`) and are refused while `MERGE_HEAD`, `CHERRY_PICK_HEAD` or `REVERT_HEAD` exists, an honest loss: an
  agent's unfinished merge is not concluded by the app at turn end; (5) a symbolic-ref alias (R6-3) is an accepted loss; (6) `core.protectHFS` and `core.protectNTFS` are never carried
  (git's defaults apply) rather than pinned. The owner's e7 rule ("any stored sandbox value") stays, with the security fixes inside it; the "was mounted" record rule (about 3 days) and the
  hooks question went to the owner for a quiet moment.
- **Integration 6a (round 6f, 2026-11-19), the supervisor's rule for item 6(a):** `home` is the HOME of the guarded child's git (product corrections P1, P2); integration 6a's P3 is
  H3-D138's extension (the supervisor's option a).
- **Round 6i integration (2026-11-25):** P3, `mergingEqualsMakeOverTheUnion`: **host-run wins**: a repository any known project runs on the Mac keeps the route withheld; a merge that cannot know
  keeps the hash (`hostRunHolders: [hash: Set<ProjectID>]` in `HostGitTrustOwners.union`; not "sandboxed wins"). Class T/P policy: a product defect found by a test goes to the next fix round and the
  test stays failing; only class-T repairs keep every expectation.
- **Integration 6e (round 6j, 2026-11-25):** T6i-11's wish to log `String(reflecting: error)` is withdrawn (H3-D226). The four log lines of the recovery list (acknowledge, restore the branch, release, End Rebase) and `WorktreeManager`'s `why=` line go back to the description of the error.
- **Round 6k (2026-11-26):** M37' says "Shift-Command-Period", Apple's modifier order, as the existing `finderShowHidden` text does (applied in integration 6f); the M8 wording 6k changed is dead code
  (`HostGitNoticeTexts.text` answers first), so its proof row `k-m8` is dropped and the wording is to be deleted. **Round 6l is the LAST fix round of landing 1** (one or two writers); the size-bound class
  (H3-D190, H3-D219) is closed as a table, **and this document states that the table is not a completeness proof**: the class goes away only with landing 1b.
- **H3-D227 (2026-11-26) is a ruling made but NOT built** and is not part of this as-built record: see the placeholder after H3-D226.

**AS BUILT, app round 6l, the 6l correction and package round 10 (second as-built pass of 2026-11-26).** This replaces the place that the first pass left here ("ROUND 6l AND THE FINAL INTEGRATION: TO BE FILLED") and continues the
numbering in the form of the entries above. Sources: for round 6l the three writers' reports, integration 6g, the review RL and the fifth facts worker; for the correction the 6l-fix, WAPP and RM writers' reports, integration 6h, the review of the
correction and the freeze report; for package round 10 the plan `h3-sdk-r10-plan.md` and, above all, its closure audit (which says what was built, built differently, and left as a limit), with the writers', fix writers', reviewers' and integration reports it cites;
for Linux and musl the final Linux worker's report; for the owner's answers and the supervisor's rulings the supervisor's log. **Numbering:** H3-D227 (the carried patch's link rule, **amended** by the correction), H3-D240 (the fold), H3-D241 (the rebase-state
bounds) and H3-D242 (the pre-land hook ended by process group) are the app's; H3-D228 to H3-D239 are package round 10's, as its plan numbers them, and **H3-D243** is the follower's marker guard as built (the plan gave it no number; the closure audit asked for one, and the
supervisor gave it). The sentence at the head of this subsection that "H3-D227 belongs to round 6l and is not built", the last bullet of "Rulings and decisions without an H3-D number" above ("H3-D227 (2026-11-26) is a ruling made but NOT built"), and the pointers in H3-D193, H3-D214, H3-D217 and H3-D218 that say "NOT built", "under revision" or "round 6l does it", are superseded by the entries below; the old entries are not rewritten, and
the list "Earlier decisions these entries change" after H3-D242 says which they are. **Nothing here is committed or merged** (the paragraph at the top of this document). Written 2026-11-26. The refs (all under `refs/nucleic-recovery/`): round 6l `h3-6l-written` `ae9ece0937`, `h3-6l-compiled` `e02fdb4468`, `h3-6l-suites` `c1232e1a6d` (base `h3-6k-suites` `a6b783ccc3`); the
correction `h3-6l2-written` `b076816c79`, `h3-6l2-compiled` `953bf6666b`, `h3-6l2-suites` `438c61f5da`; the frozen final source, app and package together, `h3-final-source` `6abe5ca6e3`; package round 10 `h3-sdk-r9-verified` `73cfefe9dc`, `h3-sdk-r10-written` `06e99b56f2`, `h3-sdk-r10-fixed` `dfbf08c5cf`, `h3-sdk-r10-fixed2` `0723572ab1`,
`h3-sdk-r10-linux` `b8b6a28e18`, `h3-sdk-r10-mac1` `1ca730e552`, `h3-sdk-r10-verified` `8f03c0bd5d`. **"Proof rows"** below are the rows of the revert table (each: one edit that undoes the rule, and the test that must then fail). **For the rows of the app's round 6l and of its correction the figures are "run in the
final pass, see the block at the end of this section"**; the package's rows were run in its integration, and their figures are given.

*App round 6l (the supervisor's brief of 2026-11-26, no planner; the last fix round of landing 1; base `h3-6k-suites`; three writers WA, WB and WC; 16 files, six of Sources and ten of Tests, three of the tests new, +1,407 and −100 against `h3-6k-suites`).*

- **H3-D227. A carried patch that creates a symbolic link is refused when any listed path holds a byte at or above 0x80** (round 6l, WC; the supervisor's ruling of 2026-11-26 after facts F4; **amended by the correction** with a third scan pattern, below; answers A6i-2 (HIGH) for the two letter pairs the fold did not close, review RK1-0 and RJ3-1; "stop depending on Unicode tables for the dangerous case"). **As built.** `AppStore.CarriedPatchPaths` (internal) gained `createsSymbolicLink(_ patch: Data) -> Bool`, which scans the patch bytes for a LINE, at a line start (offset 0 and after each LF) and ending at LF, CR or the end of the data, that is `new file mode 120000` or
  `new mode 120000`; and `holdsNonASCII(_ paths: [String]) -> Bool`, true when any path has a byte at or above 0x80. In `carriedPatchPathsArePlain`, **immediately after the unchanged `prefix` line** (`if CarriedPatchPaths.writesBelowAnotherPath(paths) { return refuse("prefix") }`) and before `WorktreeFolders.open` and the walk,
  `if CarriedPatchPaths.createsSymbolicLink(bytes) && CarriedPatchPaths.holdsNonASCII(paths) { return refuse("nonascii-link") }`; `paths` are the forward and the `-R` listings as collected. A refusal is logged `hostgit.carry.paths refused=1 reason=nonascii-link` (a log value, not a user text; the reasons this log line can carry are
  `list`, `prefix`, `nonascii-link`, `worktree`, `name`, `link`, `kind` and `device`, never a path), `applyCarriedPatch` posts the existing note and M82, and the patch is kept as the patch file (it was written before the check). **No new user-visible text.** **Why the scan cannot be fooled by the patch's content:** the bytes come only from the app's own
  `git diff HEAD --binary` run in the old chat's work tree on the checked copy of the index (`restartInCorrectProject`), to which the hardened runner adds `--no-ext-diff --no-textconv --no-color --ignore-submodules=dirty` and for which `diff.external=` is pinned (row a4); `applyCarriedPatch` applies them only with `apply --3way`, from standard input. A content line of git's patch
  format begins with a space, `+`, `-` or a backslash, binary sections are `GIT binary patch`, `literal` and base85 lines (no space), a hunk header starts `@@`, and a name with a line feed or any control byte is C-quoted in every header line. **Ways to make a link without one of the header lines: none found** (WC's list; facts F5): a rename or a copy OF an existing link has no mode line and no index line,
  but its source must be a link in the target and the `-R` listing names it, so the descriptor walk refuses it (`reason=link`); **the walk must stay**. A typechange is two blocks and the second has `new file mode 120000`; `deleted file mode 120000` creates a link only in a reversed apply, which the app never runs (`-R` is used only with `--numstat`).
  **The ASCII claim:** for paths that are all ASCII the fold is exact on APFS (facts F4 A2: 1,959 colliding single scalars, every one canonical or a case-folding pair, so two all-ASCII names are one name exactly when equal after ASCII lowering); it is not claimed for a volume other than APFS or HFS+ (section 10, item 74). **A DEBUG seam (the supervisor's approved proposal A):**
  `@TaskLocal static var testFoldLags` in `CarriedPatchPaths`, `#if DEBUG`, default false; when true `writesBelowAnotherPath` answers false and nothing else changes; no production path reads it; it stands for "a fold that lags the kernel", so that each layer is proven alone (with the fold of H3-D240 both Todhri pairs are answered by `prefix` first, so without the seam `nonascii-link` could not be
  reached by them). **Order of the layers:** `prefix` (H3-D193, with the folds of H3-D214 and H3-D240), then `nonascii-link`, then the descriptor walk. **Honest loss:** a carried patch that creates a link (or turns an entry into one) and lists ANY non-ASCII path anywhere in it, also an unrelated one (a new link `current` and an edit of `docs/café.md`), is not applied and is kept as the patch file (section 10, item 75).
  Switch: the one `if` in `carriedPatchPathsArePlain`.
  **The amendment (the 6l correction; the supervisor's ruling after review RL and facts F5).** The review RL suspected (RL-1, HIGH if measured, from git's source) that a block whose only mode is on its `index <old>..<new> 120000` line, for a path absent in the target, would make git create a link that the two header patterns miss. **Facts F5 refuted it:** on Apple git 2.54.0 such a block never creates a link (path absent: `error: lnk: does not exist in index` or, with plain `apply`,
  `No such file or directory`; a regular file at the path: `wrong type`; an existing link: it is re-pointed, a modification the walk refuses), whether the old blob is empty or not, in text or `GIT binary patch` form (git ignores the `binary` and `-diff` attributes for a link), with the objects absent or present, with `--3way`, `--index` or plain `apply`; `old mode 120000` alone makes nothing; and the app's own `diff HEAD --binary` DOES print such a block for a link
  committed with an empty target (the review's construction). The final Linux worker measured the same on git 2.39.5, 2.47.3 and 2.56.1 (`apply --numstat -z` exits 0 and `apply --3way` refuses). **The supervisor ruled to widen the scan unconditionally anyway, as hardening against a future git and not as the fix of a live hole:** `createsSymbolicLink` has a third pattern (`isIndexLine`), a line that starts `index ` and whose last seven bytes are ` 120000`
  (line end LF, CR or the end of the data); the two older patterns are unchanged. It costs no honest patch (the review of the correction found none newly refused: such a block either names an existing link, which the walk refused before, or fails in git; only the log reason can differ, `link` before and `nonascii-link` now, and the user sees the same note and M82). The doc of the function says that the scan is sound
  **only for the app's own diff output** (review RL-2): git's `apply` also takes `new file mode 120000 ` with a trailing space, `0120000` or `+120000`, which `git diff` never writes, so a stored or foreign patch (the kept `.nucleic/carried-changes.patch`, which an agent can write) must never be judged by this check (section 10, item 73). The stale sentence of `writesBelowAnotherPath` ("merges MORE names, the safe side") was reworded (RL-4), and the doc of
  `carriedPatchPathsArePlain` names the third pattern (RM-4, applied before the freeze: one comment line). **Built differently from the supervisor's ruling text:** the seam (named above, approved), and the scan has three patterns, not two. **Proof rows** (the app's; run in the final pass): `l-link-nonascii` (`aPatchThatMakesALinkWithANonASCIINameIsRefusedWhateverTheFold`: nine runs, four Todhri cases with the seam on
  (`nonascii-link`) and off (`prefix`), and the dotless-ı case (`nonascii-link`); each asserts the exact log line, `outside` empty, no `hostgit.index.staged`, the patch kept byte for byte and no entry at the link's name), `l-link-scan` (`aPatchThatMakesALinkIsFoundByItsHeaderLine`), `l-link-ascii-pure` (`aNameThatIsNotASCIIIsFoundByItsBytes`), `l-link-order`
  (the refusal moved above `prefix`: the seven-case test would answer `nonascii-link`); of the correction `l2-index-scan` (`anIndexLineThatCarriesALinkModeIsFound`: six true and nine false rows), `l2-index-nonascii` (`aLinkMadeFromTheIndexLineWithANonASCIINameIsRefusedWhateverTheFold`, end to end, seam on; it first `#require`s an `index … 120000` line and no mode line); **pins** (they pass and have no revert): `l2-index-pin`
  (`gitRefusesALinkBlockThatHasOnlyTheIndexLine`: no link, no entry, `outside` empty, the patch kept, no `refused=1` line; it fails if a later git makes a link from the index line alone), `l-pin-honest` (`anHonestPatchStillApplies`: an ASCII link with and without the seam, and a non-ASCII file without a link, still apply), `l-pin-seam` (`theFoldSeamTurnsOffOnlyThePrefixCheck`). **Verified so far:** integration 6g's first
  build compiled with no fix and the new suites passed in five runs; integration 6h's two passes passed the correction's suites; on a Linux image `AppStoreRoundSixJCarryFoldTests` (five tests, including the nine-run test) and the index-line suite passed; the review RL and the review of the correction found the rule sound.
- **H3-D240. The fold keeps the dotless ı apart from i, and decomposes the two letters the kernel decomposes and Foundation does not** (round 6l, WB; the supervisor's ruling; answers RK1-1 and the Todhri half of RK1-0; **REVERSES the dotless-ı merge of H3-D214**). `HostPathBytes.apfsFoldKey` (signature unchanged) now reads, per name: (0) when the name has a byte at or above 0xF0, each scalar of
  `kernelOnlyDecomposition` is replaced by its decomposed spelling and then the text goes through Foundation's `decomposedStringWithCanonicalMapping` (so marks after the letter are put in canonical order); a name without such a byte goes straight to the decomposition, as before; then, per scalar: (1) `simpleFoldToASCII` (ASCII lower case, U+017F as `s`, U+212A as `k`); **(1b) new: U+0131 gives its own bytes, C4 B1**;
  (2) the `caseFoldOnly` table (unchanged, 19 entries; `caseFoldOnly("\u{131}")` is still nil, the new arm is separate); (3) the full fold (lower, upper, lower, per scalar), after which, only if it changed something, the collected text is decomposed once more. `static func kernelOnlyDecomposition(_ scalar: Unicode.Scalar) -> String?` (internal, for the tests) is a `switch` with exactly two `case` lines, **U+105C9 → U+105D2 U+0307 and U+105E4 → U+105DA U+0307**
  (the entries come from the round-6k sweep, facts F4 A4; the list is by measurement, not by proof; adding one is one line). Keys now: `i` and `I` are one key and U+0131 is another (as on the disk, where they are two names); U+0130 → `I` U+0307 → `i` U+0307 is the key of `i` + U+0307 (one name on disk, measured) and is not `I`, `i` or ı; each Todhri pair gives one key and their neighbours (U+105C8, U+105CA, U+105E3, U+105E5) their own. An ASCII name has the
  same bytes and the same cost (plus one scan for a byte at or above 0xF0). **Other scalars the lower-upper-lower fold merges and the disk keeps apart: none found** (facts F4 A1: 3,721 table pairs, every pair of a scalar of Unicode age 17.0 or older is one name on the disk except U+0049/U+0131 and U+0130/U+0069; A2: 1,959 colliding single scalars, none outside canonical equivalence or the table); not covered by any measurement are scalars of age 18.0
  (the kernel refuses them as names) and a newer kernel. **Why it matters:** the merge H3-D214 accepted as "the safe side everywhere" was not safe for `ProjectCloner.compare` and `ProjectControlCache.evaluate` (review RK-1: a user's own folder spelled with ı counted as Nucleic Control, which Delete Project can then remove); for the prefix check, the trust containment and the resolver an exact model is safe both ways, so dropping the merge opens
  nothing (review RL). Test `aFolderWithADotlessILookAlikeIsNotInsideTheControlFolder` (the exact function behind `ProjectCloner.isControlledUncached` and the trust snapshot's `isInsideAgentWritableRoot`). **Expectations changed by this decision** (reversing 6k's inversion): `theFoldMergesEveryNameAPFSMerges` (the `i`/ı row is now false, a row `I`/ı added), `theKeysOfNamesWithNoFullFoldAreUnchanged` (ı keeps its own bytes) and `finalSigmaAndSigmaAreOneKey` (the dotless line is `!=` again, as round 6j had it);
  nothing else. **The Linux fact:** Foundation on the Mac and on Linux (Swift 6.3.3) both leave U+105C9 and U+105E4 undecomposed (measured; so the pair half of `theKernelOnlyDecompositionsGiveOneKey` bites on both, and the table-pin test bites everywhere). Stale comments naming the old rule in other files (`HostGitTypes.swift`, `HostGitTrust.swift`, `ScratchContainerMounts.swift`, the resolver) were listed by WB and not edited by it; WA changed five resolver doc comments from "lower case" to
  "full case fold"; whether the others were edited later is not recorded in the notes. The package's twin is H3-D236. **Honest loss:** none; the limit L8-5 (item 53) and the over-merge it described are gone. **Proof rows** (the app's; run in the final pass): `l-dotless-i`, `l-fold-decomp` (bites only where Foundation's decomposition lacks the two letters, which is the case on the Mac and on Linux), `l-fold-decomp-table` (the table pin; bites everywhere); `k-fold-full` is restated
  (it still bites on ß, ẞ, the ligatures, U+0149, U+0587 and the containment check; `finalSigmaAndSigmaAreOneKey` no longer fails under its revert and left its list). Switch: `kernelOnlyDecomposition`, and the arm of U+0131.
- **H3-D241. The resolver bounds the rebase-state files of the other worktrees, of the main worktree seen from a linked one, and of the call's own worktree** (round 6l, WA; answers RK2-2 and RK2-3; extends H3-D190 and H3-D219; **the size-bound table remains NOT a completeness proof**, the supervisor's ruling, which this document states: the class goes away only with landing 1b). Measured in round 6k (facts F4):
  `git branch -D` and `git fetch <remote> main:refs/heads/x` read a SIBLING worktree's `rebase-merge/head-name`, `onto`, `rebase-apply/head-name` and `rebase-merge/update-refs` whole (2 GB) and block on a FIFO there; a plain `fetch origin` reads the other worktrees' `HEAD` whole (4 GB; bounded since 6k); `rebase --abort` reads `orig-head` and `autostash` whole, `--quit` reads `autostash` whole, and neither reads `strategy*`.
  **As built:** by `lstat` or `fstatat`, nothing opened for reading: absent is fine, a regular file within its bound is fine, a regular file over its bound is `unreadableState` (M37'), any other kind is `linkBelowRoot`. **Own git directory** (`ResolverNames.inspect`, every call inside a root): the table gained `rebase-merge/orig-head`, `rebase-merge/head`, `rebase-merge/autostash`, `rebase-apply/orig-head` and `rebase-apply/autostash` at 4096 and, **not in the brief**, `rebase-merge/update-refs` at 1 MiB
  (the review's smallest fix; harmless to honest work); there is no blanket limit on the rebase folders (the per-commit patch files of `rebase-apply` stay unbounded, pinned by `aLargePatchFileOfARebaseApplyFolderIsNotRefused`: a 128 MiB sparse file in the call's own and in a sibling's `rebase-apply`). **Other worktrees** (`adminStateFilesRefusal`, only for verbs with `updatesOtherRefs || readsEveryAdminDirectory`, inside a root): per `<C>/worktrees/<id>`,
  `rebase-merge/head-name` and `onto` and `rebase-apply/head-name` and `onto` at 4096 and `rebase-merge/update-refs` at 1 MiB (`otherWorktreeRebaseFiles`, `rebaseFilesRefusal(in:)`: `rebase-merge` and `rebase-apply` must be a real directory or absent, by `fstatat` without following and `openat` with `O_NOFOLLOW|O_DIRECTORY`). **The main worktree seen from a linked one** (`isLinkedWorktree` and the git directory is not `<C>`): the same five names under `<C>`.
  The verbs that run the check are every one in `updatesOtherRefs` (push, fetch, pull, branch, tag, update-ref, stash, notes, replace, checkout, switch, rebase, bisect, pack-refs, gc, reflog, maintenance, `worktree add`, the non-reading forms of `remote`, the writing `symbolic-ref`) and every `worktree` verb: every form of `branch` and of `fetch` is covered, and `checkout` too (stricter than measured; the review: `die_if_checked_out` reads the same files);
  `status` is not (measured). WA added no verb. **Not covered, not measured:** verbs that read other worktrees' `HEAD` whole without being in the list (`log --all`, `rev-list --all`, `fsck`, `repack`; the review adds `for-each-ref` with `%(worktreepath)`); the app runs none of them with `--all` that was found (section 10, item 77). Honest refusal: a 4 KiB ref name or more than about 10,000 `update-refs` lines; not realistic. The user text is the existing M37'
  (its wording limit RK2-7 stands, item 80). **Proof rows** (the app's; run in the final pass): `l-sibling-rebase`, `l-main-rebase`, `l-sibling-kind` (a FIFO at a sibling's rebase file is refused without being opened), `l-rebase-abort-files`, `l-own-update-refs` and the sibling's `update-refs` row; the suite `HostGitHardeningRoundSixLTests` has eight tests, all passed in integration 6g. Switch: the table literals (`boundedGitStateFiles`, `otherWorktreeRebaseFiles`) and the main-worktree block.
- **H3-D242. A pre-land hook that runs past its time limit is ended by process GROUP when it leads its own** (round 6l, WA; answers RK2-4, RK2-5 and RK2-6; **removes the "foreground program may outlive the kill" part of L8-4 and of H3-D217**). Measured in round 6k (facts F4) on macOS, and at the final pass on Linux (Swift 6.3.3, Foundation): a `Process` child IS its own process group
  (`getpgid(pid) == pid`, ours differs). **As built:** `NvrsionTrunk.signalHook(pid:_:)` (internal): `guard pid > 1`; `group = getpgid(pid)`; if `group == pid` and `group != getpgrp()` then `kill(-pid, signal)`, else `kill(pid, signal)` (a failing `getpgid` falls back to the single pid, as 6k did); the same code on macOS and Linux (a runtime check, no platform branch). On the time-out: SIGTERM through
  `signalHook` (it was `process.terminate()`, so the group gets it too and a shell that traps TERM runs its handler), after the unchanged kill grace SIGKILL through it, then the drains' grace as in 6j and 6k; both calls are behind `!latch.hasExited, process.isRunning`, so nothing is signalled after the exit was seen, and a normal exit signals nothing. **The tests' own cleanup (RK2-6):** the hook tests record each program's pid with
  its start time (`ps -o lstart=,stat=`) and kill only a program that is still the same process and not a zombie (they fall back to `kill(pid, 0)` only if `ps` cannot run). **Remaining limits** (the comment in the code says them): a program that left the hook's group (`setsid`, a daemon) can outlive the time-out, and there is a microsecond window between the reap and the handler in which a pid could be reused (section 10, item 57).
  **Proof rows** (the app's; run in the final pass): `l-hook-group` (`aHookWithAForegroundChildIsEndedWithItsWholeGroup`: under the revert the child still runs after 3 s; a macOS row; where the hook does not lead a group the child half is skipped; on Linux the test ran with the child half taken and passed), `l-hook-term` (`aHookThatTrapsTermRunsItsHandler`: under the revert the land returns only after the 20 s kill grace and no marker is written, under the 30 s watchdog). Integration 6g: all five hook tests passed in 1.8 to 3.9 s, the watchdog
  never fired, and the land of the trap test returned in about 1.8 s with the handler's marker present. **The Linux-only finding of the final pass (a stated limit, not fixed in this landing; the supervisor's ruling):** on Linux a hook that exits at once but leaves a background program is NOT reported as exited until that program ends: `sh -c 'sleep 4 & …; exit 0'` makes `Process.terminationHandler` fire at 4.00 s (three of three runs, also when the program was
  started with `setsid` and its output redirected), the shell sitting as a zombie until then; with `sleep 31` it did not fire within 15 s; a hook that just exits is reported at 0.00 s. So `runPrelandHook` sees no exit within its 10 s limit, answers "pre-land hook timed out after 10s", ends the group, and **the land is rejected on Linux where macOS lands it** (`aHookWhoseChildKeepsTheStreamReturns` fails in 10 of 10 runs there; the other four hook tests pass).
  **Measured remedy (not built):** a `waitpid` on a helper thread reports the exit at 0.00 s (three rounds), and polling `waitid(P_PID, pid, WEXITED|WNOHANG|WNOWAIT)` every 10 ms at 0.01 s (three rounds; `WNOWAIT` leaves the zombie to Foundation, so the pid cannot be reused before Foundation reaps it). `runPrelandHook` is reachable from `nucleicd` by reading (`NvrsionTrunk.land`, from `AppStore.handleNvrsionEvent`).
  The hook suite's test process also crashed (SIGSEGV in libdispatch's event loop) in 4 of 10 parallel whole-suite runs and in 0 of 6 with `--no-parallel`; 100 hooks in a standalone program with the hook's launch recipe (one and five in flight, twenty rounds each) did not crash, so the notes show no sign that the product can crash; the round-6k Linux worker never ran this suite, so there is no baseline (section 10, item 82).
  Switch: `signalHook`.
- **Earlier decisions these entries change** (one line each; the old entries stand). **H3-D214:** its "it merges dotless ı with i" and its "safe side everywhere" are reversed by H3-D240, and its two Todhri exceptions are closed by H3-D240 and H3-D227. **H3-D193:** its `prefix` check stays first; H3-D227 is its second line of defence and is no longer "not built". **H3-D217:** the stated limit that a foreground program of the hook can outlive the kill is removed by H3-D242 (a program that left the group, and the cancelled caller that waits
  for the exit or the limit plus two graces, stay). **H3-D218:** the post-clone backstop now clears only the lock bits (`fchflags(fd, st_flags & ~mask)`, the unlink before the close, and on a failed unlink the descriptor and the temporary stay set so that `create`'s clean-up clears the bits again; RK3-2) instead of `fchflags(fd, 0)`; its "no failing test" is closed for the macOS part (`aLockedCloneFoundAfterTheCheckIsDiscarded`) and not for a clone with a system flag (item 78).
  **H3-D219 and H3-D190:** the table is extended by H3-D241. **H3-D209 and H3-D214 (the fold):** gain H3-D240's arm and two decompositions.

*Findings of the review of round 6l (RL-1 to RL-5) and of the review of the correction (RM-1 to RM-7), and what became of each.* The review RL read `h3-6k-suites`..`h3-6l-written` (16 files): **RL-1** (HIGH if measured): refuted by facts F5, the scan widened as hardening (H3-D227's amendment). **RL-2** (LOW): the scan is sound only for the app's own diff output; the doc says so; item 73.
**RL-3** (LOW, suspected, SMB with 8.3 short names): a stated limit, item 74. **RL-4** (nit, stale doc): fixed by the correction. **RL-5** (nit, "…untouched. the operation was cancelled"): fixed by the correction, differently (the text change in 3.10, M98). The review's verdict on the rest: the fold, the bounds, the hook, the backstop and the proofs clean, every traced proof row failing under its revert by reading.
The review of the correction (`h3-6l2-review`, `h3-6l-suites`..`h3-6l2-written`, five files) found the scan and the banner **clean** ("honest patches newly refused: none") and **seven LOW findings**: RM-1 (P3's pinned leg could pass on a side that sets no `GIT_ALLOW_PROTOCOL` at all: an expectation `proto != "unset"` added), RM-2 (the parity stand-in's `sleep 1` was too short under load for the P5 reverts to bite: `sleep 5`), RM-3 (the pin's target repository
had non-default `core.ignorecase` and `core.precomposeunicode`: set up with git's defaults, as J3's is), RM-4 (the doc of item 2b: applied), RM-6 (the parity fixture's scratch folder was left behind if its set-up threw: cleaned up) — all five applied by the RM writer before the freeze; **RM-5** (a raw `\(error)` in "Move failed saving the project; …", pre-existing: item 79) and **RM-7** (the proof text of the P4 revert named a line that occurs twice in the resolver: the final table anchors it on
the whole `pseudoRefsAtLooseRefLimit` line) are not code changes. **Round-6k findings that round 6l closes** (the review's section 9): RK1-1, RK2-2, RK2-3, RK2-5, RK2-6, RK3-1, RK3-3 and RK3-4 closed; RK1-0 closed once facts F5 refuted the last form; RK2-4 closed on macOS by the review and on Linux by the measurement of the final pass (item 76); **RK3-2 closed without proof** (its test would need a system flag, which needs root; item 78).

*The 6l correction and the app side of package round 10 (three edit-only writers: 6l-fix, WAPP and the RM writer; five files at `h3-6l2-written`, 1,133 insertions and 6 deletions against `h3-6l-suites`, and three of those files changed again by the RM writer).* **6l-fix:** the third scan pattern, the doc (RL-2 and the F5 facts), the stale sentence of RL-4, and RL-5 done differently: the phrase "the operation was cancelled" is shared by End Rebase's banner
(after a colon), M69b (inside parentheses) and the move's banner (after a full stop), so `moveFailureReason` and the End Rebase arm were left alone and a new `AppStore.moveFailedText(_:)` (next to `moveFailureReason`) composes the move banner's sentence and capitalises the first letter only for a `CancellationError`; the three move-failure sites call it. **User-visible text:** exactly one changed (3.10, M98). **WAPP:** the two musl import blocks (H3-D238, below) and the parity suite
`HostGitPackageParityRoundTenTests` (suite "Host git: package parity, round ten", `#if DEBUG && !os(Windows)`), rows **P1 to P5**: one recording stand-in `git` per side (`git version` goes to the real git, every other call is logged with its `GIT_ALLOW_PROTOCOL` and argv, a call carrying `rm` floods 512 KiB on standard error and waits), two fixtures per test (the app's runner and the package's `GitRunner`), each in its own scratch folder `nucleic-tests-r10-<8 hex>`, an empty global
git configuration, no system configuration, HOME in the scratch; each row asserts that both sides give the expected outcome (refused, ran, threw after the spawn) AND the same one, each with a positive leg on the same fixture so that a blanket refusal cannot pass. **P1** `worktree add` with a dash-leading second operand (six forms with `-m` after `--` or `--end-of-options` refused, two honest forms run); **P2** `update-index … --force-remove` as a staging form while staging is unavailable
(both profiles can be put in that state through public calls: a repository `core.excludesFile` outside the repository); **P3** `ls-remote -b origin <bundle>` keeps the `--upload-pack` pin and gets no `file` transport, while the control call for a real bundle has neither; **P4** oversized state files (`CHERRY_PICK_HEAD`, a sibling's `rebase-merge/onto`, `rebase-merge/orig-head`) refuse the calls that read them, each against a 14-byte twin;
**P5** a write that floods runs to its end and throws on both sides (`rm -f --cached`, limit 64 KiB on each side; `ls-files` afterwards shows the index was committed). **The suite reaches the package by `@testable import HydrangeaCore` for exactly three task-locals, in one file-private helper `r10SdkScope`** (`HostGitSDKProfile.$testUserGlobalConfig`, `$testConfigHome` and `HostGitHardening.$testDefaultCapturedOutputLimit`), so that the package never lists
the real user's git configuration (the ruling "option A", below); it compiled as written. **Integration 6h:** compiled with the package at the first build (373 s, no error, no fix); pass 1 of 187 runs (186 green) and pass 2 of 196 runs (195 green), the one red run being the known older intermittent test (section 10, item 109); the parity suite 5 of 5 in six runs; a run with a bounded copier of the stand-in logs found no line that names the user's home or git configuration.
**The freeze:** the final source includes the RM writer's changes; its build took 124 s and the parity suite, the 6l files and the other touched suites passed in 15 of 15 runs. **A fact found at the freeze (not a defect of the suite): on the pinned `ls-remote -b` call the app sets `GIT_ALLOW_PROTOCOL` to the list `https:ssh:http` (no `file`), whereas the package sets it to an EMPTY value (git then allows no transport at all): the package is stricter** (item 108).
**Proof rows of the parity suite** (defined for the final pass and run there; each edit undoes one side, and only that side's test fails): `r10-wapp-P1` app and package (`forwardedBranchName`), `P2` (`updateIndexStagesAPath`), `P3` (`sourceOptions(verb:)`, `isBundleSource`), `P4a`, `P4b` and `P4c` (the three table entries, app and package; P4a is anchored on the whole `pseudoRefsAtLooseRefLimit` line), `P5` (`drainsPastLimit`), and `r10-wapp-1` (= `r10-wb-1`, the same edit as P5 on the package side): 15 rows of the final table.

*Package round 10 (plan `h3-sdk-r10-plan.md`, with the planner's findings table of 50 rows; written 2026-11-26; the owner's answers of the same day below). Nothing under `hydrangea/` was edited by app rounds 6i to 6l. No `public`, `open` or `@_spi` declaration was added, removed or changed and no `package` declaration was promoted to `public` (checked with `git diff -U0` between `h3-sdk-r9-verified` and `h3-sdk-r10-verified` over `hydrangea/Sources` and `hydrangea/Plugins`); the one `package` addition is four methods of the existing `LaneFolder`.*
**How it ran:** a planner (the plan); six edit-only writers in one wave (WA1 classifiers and environment, WA2 state bounds, WB the runner's drain, WC the parked-edit Discard, WD lane replica, fold and the follower's guard, WE musl); three adversarial reviewers on `h3-sdk-r9-verified`..`h3-sdk-r10-written` (**RR-1 and RR-3: NOT READY**, with RR1-1 and RR3-1 (HIGH) as the blockers; **RR-2: the drain is correct, no critical or high finding**); a fix step of three writers (FA state bounds, FB the guard and the export, FC the drain's proofs and comments);
a fourth reviewer on the fix step (**RR-4**, which found that the guard still failed open: RR4-1, HIGH); a last one-writer fix (FD); WAPP (above, after the app's final pass); then integration: the Linux glibc worker (build 1 had **three compile errors, all in one new test file, fixed as C1 to C3**; one class-T repair T1, because a test's own `commit` needed `--allow-empty`, the package profile's old rule; one test made to bite, T2; and the approved expectation flip of Q-A6), the first Mac worker (cold build 531 s, 0 errors, 33 filters all passing),
the second Mac worker (**the proof table of 69 reverts, then the whole package**) and the closure audit. **The reviewers' findings: 26** (RR-1 seven, RR-2 seven, RR-3 eight, RR-4 four; "RR2-3" does not exist): **8 closed with proof, 2 closed by compiling, 3 by reading, 1 partly (RR2-7), 10 stated limits, 2 open and never measured** (RR3-6 and RR3-7). **The plan's 50 rows** (the closure audit, at its date): 25 closed with proof, 1 by compiling, 14 by reading, 3 partly (the musl record and the parity reverts; the musl record has since come back, see H3-D238, and the parity reverts are in the final table), 4 stated limits and 3 later. **Verified:** Linux glibc, 34 filters (the seven new suites and 27 neighbours, 670 tests) per git, on git 2.39.5, 2.47.3 and 2.56.1; the Mac, the whole package, **6,992 Swift Testing tests in 705 suites and XCTest 43 with 0 failures, with two known environmental issues** (item 106); the gates (convergence 553 pass, 0 drift, ABI 545 of 545; purity files 735, hits 186, unclassified 8 (the baseline's own), stale 0; the fixture digest unchanged; `hydrangea/Package.resolved` and
`Package.swift` unchanged). **Proof table (`h3-sdk-r10-proof-rows.tsv`, 73 lines): 69 reverts run on the Mac, 68 bite and one does not (`r10fa-2e`, a declared pin on case-insensitive APFS; it bites on Linux); four lines are not runs (`r10-wc-2-final`, a declared pin; `r10fa-4`, a doc; `r10fa-5`, Linux only; `r10fb-5`, a declared pin: git cannot produce the malformed line); 20 reverts run on Linux (git 2.47.3), all 20 bite** (`r10-fd-2` only after T2); 49 of the Mac's 69 were not run on Linux.
**The owner's answers of 2026-11-26** (the supervisor's log): all thirteen public behaviour changes of this round with their recommended defaults (Q-A1 to Q-A13; Q-A6 both halves, Q-A7 the full table, Q-A9 per site); **round 9's seven public behaviour changes approved after the fact** (Q-B; item 1's kill of writes replaced by the drain); the static musl build **kept manual for now** (Q-C, option 3; the CI port is a later task); the follower's marker guard **added** (Q-D). Taken as defaults without asking: Q-E1 (the app's staging list lacks `sparse-checkout`: the app's next round), Q-E2 (`hydrangead` on musl: not now), Q-E3 (the order: writers first, WAPP and the integration after the app's final pass).

- **H3-D228. A git call that is not a read, with a location or an init target, is not killed at its capture limit: it drains to its end** (package; P10-5, R9-4, TW-X6i-2; twin of H3-D178; Q-A1). **As built:** `verbClass(of:) != .read` and a location or an init target (`drainsPastLimit(_ call:)` in `GitRunner.swift`, set where `HostGitCallState` is made): the readers stop keeping bytes and read on to the end of the stream (or to the call's time limit, which still kills it); the after-call checks (`checkWrittenNames`,
  `checkInitTarget`, `noteAutostashRaced`) and the profile's after-steps run on git's REAL status; then the call throws `HostGitSDKRefusal.readOutputTooLarge`. A read, a call with neither a location nor an init target (pass-through programs, `clone`, `config --file`, `ls-remote <url>`, the probes) and a cancelled call are killed as in round 9; the redirected path stops writing a file that passed its limit, keeps draining the pipe, empties the file at the end and throws after the steps; a failed file write on a
  draining call keeps draining and returns the status-128 result after the steps (built, no test: item 100). A draining reader checks the abort before it reads on (TW-X6i-2, `readToEndOrAbort`: `if abort.hasFired { break }`), so a writer that outlives git cannot keep a discarding drain going. **BUILT DIFFERENTLY from the plan (WB's deviation 1):** the plan wrote `overflowed && !drains` and kept the killed block after it; built `overflowed && (!drains || killed)` (streaming also `|| producerError != nil`):
  a draining call that is killed anyway (time limit, cancel, the post-exit sweep) or whose producer failed throws `.readOutputTooLarge` (or `CancellationError`) with no after-step, not `GitError.timedOut` or the producer's error, because round 9's order, the refusal at the limit first, is kept (proven by `r10-fc-1a` to `-3`). **Also as decided and unlike the app:** `clone` and `config --file` writes have no location and are not drained (RR2-2; item 84). **Honest losses:** items 83 and 84, and the limits 97 to 100.
  **Proof rows (run):** `r10-wb-1` to `-4` (Linux and Mac), `r10-wb-5` (the abort rule, by value, no hang), `r10-fc-1a` and `-3a` (both), `r10-fc-1b`, `-1c`, `-2`, `-3b`, `-3c`, `-4a` to `-4c` and `-5` (Mac), `r10-fd-2` (both; a flood on standard error alone); the branch with no test is the drained file-write failure. Reviews: RR2-1 to RR2-8. Switch: `drainsPastLimit(_:)`.
- **H3-D229. The package bounds the state files git reads whole, in the main git directory and in the linked worktrees' admin folders** (package; R9-2, R9-3, TW-Y6i-1, TW-D219, TW-RK2-2, TW-RK2-3, TW-6lWA-*; twin of H3-D190, H3-D219 and H3-D241; Q-A7). Step 5a's `checkFilesReadWhole`, by `lstat` or `fstatat` without following links and with nothing opened except the one-line `HEAD` files already bounded: kind absent or regular (another kind is `.linkBelowRoot`), over the bound `.repositoryStateTooLarge`.
  The table is `boundedStateFiles` (`fileprivate static let`, rows `(path, limit, mainOnly)`, read by `checkFilesReadWhole` and `adminEntriesHold`): `HEAD`, the loose ref `HEAD` names, `CHERRY_PICK_HEAD`, `REVERT_HEAD`, `REBASE_HEAD`, `ORIG_HEAD`, `AUTO_MERGE`, `BISECT_START` and the one-line rebase files at 8 KiB (`adminFileLimit`); `MERGE_HEAD`, `FETCH_HEAD`, `sequencer/todo`, `rebase-merge/git-rebase-todo` and `done` and the reflog of the ref `HEAD` names at 64 MiB (`stateListLimit`);
  `logs/HEAD` and `<C>/logs/refs/stash` at 16 MiB (`headReflogLimit`); `rebase-merge/update-refs` and `<C>/info/grafts` at 1 MiB (`repositoryConfigLimit`); a rebase folder must be a real directory or absent; `rebase-apply`'s patch files are not bounded. An admin folder that cannot be opened for any reason but `ENOENT` refuses (R9-3: `EACCES` no longer skips it). Measured (integration): git reads a loose ref whole (a 2 GiB sparse `refs/heads/main` costs 2.1 GB on Linux and 2.1 to 5.4 GB on Apple git), `status` reads
  `REVERT_HEAD` and `CHERRY_PICK_HEAD` whole and not `REBASE_HEAD`, `AUTO_MERGE` or `ORIG_HEAD`. **BUILT DIFFERENTLY from the plan, in five points:** (1) the two reflog bounds (`logs/HEAD`, the reflog of the ref `HEAD` names) apply in `<C>` and the call's OWN admin folder only, not "every admin folder" (the supervisor's ruling on RR1-2, parity with the app; `isOwn` counts a folded look-alike as own, the stricter side), so one long-lived lane cannot refuse every call of the repository; (2) a reftable repository
  answers `.reftable` first (RR1-1: the first form called its stub `HEAD` a bad ref name, `.linkBelowRoot`, and broke the existing test `reftableRepositoryRefused`; the fix restores round 9's answer and runs before any bound); (3) a row for the loose `refs/stash` was added (RR1-3; app parity; 8 KiB); (4) the ref-name rule has a UTF-8 clause the plan lacked (a non-UTF-8 target refuses every located call; RR1-4; item 96); (5) the rule takes any `refs/…` name, not only `refs/heads/…` (stricter: the loose ref is bounded wherever it lies below `<C>`). **Honest losses and limits:** items 85, 86, 87 and 96, and the owner lines of item 107 ((2), (4) and (5)).
  **Proof rows:** `r10-wa2-1`, `-1b`, `-2`, `-2b` to `-2g` (Mac; `-2f` and `-2g` are pins that bite), `r10-wa2-3` (Linux as uid 1500, and Mac), `r10fa-1a` to `-1d`, `-2a` to `-2e`, `-3` (Mac; `fa-1a`, `fa-2a`, `-2b` and `-2e` also on Linux; **`r10fa-2e` is a declared pin on APFS**), `r10fa-5` (Linux only). Reviews: RR1-1 to RR1-7. Switch: `boundedStateFiles`.
- **H3-D230. `worktree add` is read whole before the decision** (package; P10-1, TW-Y6i-4; the app's H3-D192; Q-A2). An explicit `-b` or `-B` name starting with `-` anywhere refuses; `--detach`, `-d` and `--orphan[=]` exempt the derived name and `--no-detach` and `--no-orphan` (exact or abbreviated to three bytes or more) clear the exemption; options after operands count; with two operands or more, a second operand starting with `-` refuses whatever the options (measured on Apple git 2.54.0: otherwise git
  renames the current branch). **Built as decided,** with the app's own test forms (`-m` after `--` or `--end-of-options`; the plan's rows were wrong). Proof rows `r10-wa1-1` and `r10-wa1-2` (Mac); parity row P1 (both sides). Switch: `forwardedBranchName`.
- **H3-D231. A bundle source is recognised only after options known exactly for that verb** (package; P10-3; the app's Y6h-2 rule; Q-A4). `sourceArgument(verb:rest:) -> String?` (`fileprivate`, new), ported from the app's `sourceOptions(verb:)`; `--` and `--end-of-options` make the next argument the source; any other dash argument means "no bundle", and the same function decides `location`'s ls-remote step (an unknown option means "walk the location").
  **Built as decided.** On Linux git 2.39.5 `ls-remote -b` is a usage error (129): harmless, git refuses it itself. Proof row `r10-wa1-4` (Mac); parity row P3. Switch: `sourceArgument`.
- **H3-D232. On macOS the bundle test's containment compares keys, not bytes** (package; P10-10; twin of H3-D177; Q-A5). Source and repository roots are keyed by `HydrangeaPathBytes.foldKey`, then a leading `/system/volumes/data/<entry>` (the app's measured `firmlinkedEntries` list of macOS 27.2) is rewritten to `/<entry>`; inside by key means no bundle; other platforms unchanged. `containmentKey(_:)` (`fileprivate`, `#if canImport(Darwin)`).
  **Built as decided,** plus a test on both platforms (`aBundleInsideTheRepositoryIsNoBundle`, since the key is `fileprivate`). Measured: libc `realpath` keeps the `/System/Volumes/Data/…` spelling (so the test's premise holds). Proof rows `r10-wa1-7` (Darwin only) and `r10-wa1-7b`. Honest limits: items 88 and 95. Switch: `containmentKey`.
- **H3-D233. Every package call gets `GIT_ADVICE=0`, and a call with no location runs with trace2 off** (package; P10-7; twin of H3-D168; Q-A6, both halves). `prepare` locks `GIT_ADVICE=0` over the caller's environment and gives a call with `commonDirectory == nil` the three trace2 targets at `0` as inert calls already had; profiled calls keep the user's trace2. **Built as decided; it flips one round-8 expectation, approved (Q-A6):** `readsWithoutTheProfileRunWithTrace2Off` expected `GIT_TRACE2` `"1"` for an unlocated call and now expects `"0"` (with its doc line); the new value is the stricter one.
  Git before 2.46 ignores `GIT_ADVICE` (item 94). Proof rows `r10-wa1-5` and `r10-wa1-6` (Mac). Switch: the two lines in `prepare`.
- **H3-D234. After a failed undo the replica never claims content the disk does not hold** (package; R9-1; Q-A8). `LaneReplica.undo(_:)` records at a path it left in place the entry the rollback left there (what the disk holds), not the tip's; `.clearedNotPutBack` paths take no entry and both kinds are added to `partialPaths`; a reset (`finishReset`) treats every `.notRestored` path as dirty (written when the owner's listing has it, removed when it does not). **Built as decided;** the writer's recipe for `aResetRewritesAPathNotRestored` differs from the plan's, which did not leave the path "not restored".
  Honest limits: items 101 and 104 (RR3-4 and RR3-7). Proof rows `r10-wd-1` and `r10-wd-2` (Mac). Switch: the line after `state = rollback.state` in `undo`, and the `writes`/`removals` filters of `finishReset`.
- **H3-D235. The parked-edit Discard reaches the checkout only through the replica's descriptor gate** (package; P10-4, HIGH in kind and LOW today because the app's flag `nucleic.convergence.implicitLocks` is off; Q-A11). `HydrangeaNodeLanes.discardParkedEdit` builds `LaneFolder(root: <the root lane's root>, anchor: nil)` and writes, links and removes only through four new `package` methods of `LaneFolder`: `writeFile` (an exclusive temporary beside the path, `fchmod`, `fsync`, `renameat`), `createSymbolicLink`
  (`symlinkat` and `renameat`), `removeItem` (a link is unlinked as itself) and `kind(at:)` (read only). A link at ANY directory component refuses the change: `.laneVersionUnavailable` for the file and link branches (nothing changed, the edit stays parked); no path below the root is used after the walk (`committedBlob` only reads, through `git cat-file` into a temporary file). **Built as decided,** with one branch as the decision says and the reviewer questioned: when the lane lacks the path and a link on its folders
  kept the removal from happening, the discard still drops the parked edit and answers `.discarded` (RR3-5; item 102; owner line 107 (6)); the gate has no reserved names (RR3-6; item 103). The app's flag stays `false` (D-K6); whether it is now turned on is not recorded in the notes. Proof rows `r10-wc-1`, `r10-wc-2` (the nested form bites), `r10-wc-2-alt`, `r10-wc-3` and `r10-wd-4` (both platforms in the audit's table); `r10-wc-2-final` is a declared pin and `r10-wc-pin` a pin that bites (Mac). Switch: the `LaneFolder` made at the top of `discardParkedEdit`.
- **H3-D236. The package's name fold applies the two kernel-only decompositions** (package; TW-S6i-3b; twin of H3-D240; Q-A13). `HydrangeaPathBytes.kernelOnlyDecomposition(_:) -> String?` (internal) with exactly two `case` lines, U+105C9 and U+105E4, applied before `fold`'s decomposition; U+0131 is left to Foundation (TW-RK1-1; item 90). **Built as decided.** Proof rows `r10-wd-5` (the byte comparison `sameFolded(whole, spelled)` fails first, and the table pin as well; the pair half is Mac only) and `r10-wd-5b`.
- **H3-D237. Per-site capture limits, not a new default** (package; R9-5, R9-7; Q-A9 per site, Q-A10). The snapshot's dirty check (`HydrangeaSnapshotter.swift:241`) and the transfer's clean check (`HydrangeaNodeLanes.swift:9844`) pass 256 MiB of `status --porcelain` output; `LaneGitSeeder.export` passes Σ `blob.size` + 128 × `blobs.count` (the empty export keeps a 128-byte limit and succeeds as before: RR3-8, fixed by FB). **BUILT, ONE PART MISSING:** the plan's "a DEBUG pin each" for the two 256 MiB sites was not written, so no test reaches either at any scale (item 89).
  Proof rows `r10-wd-3` (the limit removed; Mac) and `r10fb-4` (the empty export; both). The 64 MiB default stays.
- **H3-D238. The static musl build: diffs 1 and 2 applied as written, diff 4's two hunks in the app, diff 3 not** (package and app; P10-8; Q-A12, Q-C). WE applied diffs 1 and 2 by hand (`git apply --check` before and `-R` after: exit 0; the `#if canImport(Glibc)` of `ControlSocketTelemetry.swift` is the plan's intended hunk, since on musl `SOCK_STREAM` is a plain `Int32`); WAPP applied the two remaining hunks of diff 4 (`Grok/GrokAuthFile.swift`: a nested
  `#if canImport(Musl) … #elseif canImport(Glibc) … #endif` inside the `#else` of `#if canImport(Darwin)`; `SpawnSignalMask.swift`: the same for its `Glibc` import); the first hunk, `HostGitPlumbingCommit.swift`'s `import HydrangeaCore`, is already in the tree and lands with landing 1's commit (P10-8e), which closes the statement of the 2026-11-24 status paragraph that the static build is broken "by one new app file"; nothing changes on Darwin or glibc. Diff 3 (`hydrangead`) is not applied (item 92; owner default Q-E2).
  **The record at the final state** (the final Linux worker, from `h3-6l2-compiled` and `h3-sdk-r10-verified`, whose package aggregate is `95c8c080e3ee4232e197dc701c4e9be0ff11c06fa2d95a5beeb51dc0a0c3179d`; Swift 6.3.3; a scratch container with 4 GiB of memory; **the release builds need at least 4 GiB of memory and 8 GiB of swap**, 4 GiB of swap was reached after 15 minutes): the app's daemon `nucleicd` **builds on glibc** (603 s, 0 errors, dynamically linked, never executed) and **four static musl builds link statically** (`statically linked`, `readelf -d`: no dynamic section,
  no `INTERP` or `DYNAMIC` program header): aarch64 debug 613 s and release 1,844 s; x86_64 debug 590 s and release 2,006 s (sha256 of the four binaries `4a1d4fc6…30f372`, `5d015756…0526f1`, `bd51a553…5299e7`, `80d10e4d…5a77e0`); `HydrangeadControl` compiled for both architectures (129 s each); **the probe `MuslRuleProbe`** (a stray-descriptor check through `GitRunner.run`, with a control that fails when the close loop is missing; the ten loopback forms of `publishableCloneURL` refused and `ssh://[2001:db8::1]/repo.git` published;
  the volume-type rule on ext4, tmpfs, overlayfs and a FUSE share; and the state-file bound refusing a 16 KiB `refs/heads/main`) passes on every run (aarch64 natively as root and as a normal user, x86_64 under `qemu-x86_64-static` as root and as a normal user), and **its revert bites** (with the close loop disabled `endOfFile=false after 2.70 s`). `nucleicd` itself was never executed (it starts a daemon and contacts the production relay). Static Linux SDK 0.1.0 for Swift 6.3.3, sha256
  `87c3eaf908e67c0e13a84367119e12273cec1d2cd3d81f7d74bb36722d6b607b`; SQLite 3.54.1 (amalgamation 3540100), sha256 `0a9c8e34352dad46006aa82836d5383bff9dc6bc9ce5a60553c05aa30e6ad1f9` and SHA3-256 `92281c86e2957f9b9305890f9ac04204caa7b677cc868dc326d942689df28e30` (the published value). SwiftPM rewrote the copy's root `Package.resolved` once while the probe target was built (the manifest hash changed and the `sparkle` pin, which the Linux manifest drops, went); the worker restored it to its original bytes, and the copy's `Package.swift` and
  both `Package.resolved` ended with their original hashes. **By hand** (the owner keeps it manual, Q-C): install the SDK from `download.swift.org` with its checksum (`swift sdk install … --checksum 87c3eaf9…`); compile the SQLite amalgamation with the toolchain's `clang --target=<arch>-unknown-linux-musl --sysroot <musl-1.2.5 sdk>/<arch> -O2 -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_COLUMN_METADATA -DSQLITE_ENABLE_FTS5 -DSQLITE_ENABLE_RTREE -DSQLITE_ENABLE_SNAPSHOT -DSQLITE_ENABLE_DBSTAT_VTAB` into a `libsqlite3.a` in the SDK's `usr/lib`, with the headers in `usr/include`; then
  `swift build --swift-sdks-path <sdks> --swift-sdk {aarch64,x86_64}-swift-linux-musl --scratch-path <big folder> -j 2 [-c release] --product nucleicd`; then `file` and `readelf -d` on the result. The full commands are in the final Linux worker's report, and `scripts/build-nucleicd-linux.sh` does the x86_64 release version (it takes the newest SQLite amalgamation listed on sqlite.org: item 93). **No test runs on musl** (the Static Linux SDK 0.1.0 has no test framework: item 91). The closure audit's "musl pending" for P10-8a and P10-8d is closed by this record. Switch: none (a build proof).
- **H3-D239. `sparse-checkout` and `bisect` (every form) are staging forms** (package; R9-6, TW-Y6i-7; Q-A3). Over-inclusion only adds row g's checks and the refusal while the profile's staging is unavailable; the package sends neither. **Built as decided.** **P10-2 (`updateIndexStagesAPath` reads `--force-remove` in order, cleared by a prefix of `--no-force-remove` of six bytes or more) has no decision number of its own in the plan's section 2; this record puts it here, beside H3-D239, because the same Q-A3 covers both:** the plan and the notes give it no other number.
  Proof rows `r10-wa1-3` (P10-2) and `r10-wa1-8` (the two forms); parity row P2. The app's own staging list lacks `sparse-checkout` (item 110).
- **H3-D243. The follower refuses a huge or non-commit convergence marker before git inflates it, and fails closed** (package; INT7-GUARD; the owner's answer Q-D "add the guard"; the ruling "fail closed unconditionally"; the plan gave it no number, the closure audit asked for one and the supervisor gave this one). `ProjectConvergenceFollower.refuseHugeMarker` (private) runs `for-each-ref --format=%(refname) %(objecttype) %(objectsize) <markerRef>` (output limit 4096) before the follower's first marker read at its three sites (`replayRoot`, `recordApplied`, `recordLaneApplied`); `markerRef` is `refs/nucleic/convergence/applied/` plus
  `refComponent(writer)` (every character outside `[A-Za-z0-9_-]` becomes `-`, so the pattern holds no glob character); the line of the EXACT name must have the type `commit` and a size of 0 to 65,536 bytes (`(0...(64 << 10)).contains(size)`), else `.repositoryStateTooLarge`; a missing marker prints nothing with exit 0 and the guard returns (measured on four gits); **a non-zero exit of the call now throws `.repositoryStateTooLarge`** (RR4-1). **BUILT DIFFERENTLY from the plan and from the owner's question:** the plan and Q-D said `cat-file -s <marker>` first;
  it refused every first follow (RR3-1, HIGH: `cat-file -s` of a missing ref dies with a line longer than the limit), and FB replaced it with `for-each-ref`, which prints a tag's own type and size and never inflates the object (3.6 to 4.1 MB of memory for a 100 MiB marker, against 106 MB for `rev-parse <ref>^{tree}`) and so also closed RR3-3 (an annotated tag defeated the size rule: the type rule refuses it); the review RR-4 then found that a planted `packed-refs` line `<oid> <marker>/x` naming a garbage object
  makes the listing exit 128 (measured on Linux git 2.39.5, 2.47.3 and 2.56.1 and on Apple git 2.54.0: exit 128 on all four; git 2.56.1 and Apple 2.54.0 print the marker's own line before failing, git 2.39.5 and 2.47.3 print nothing), so the first fail-open form (`guard result.ok else { return }`) let the follower go on to `rev-parse <marker>^{tree}`; FD made it throw. A round-9 test changed its expectation by this decision (`aPlantedHugeMarkerMessageIsRefusedNotReadAsNoFloor` now expects `.repositoryStateTooLarge`; the protection the old expectation gave moved to `r10-wd-7`). **Honest losses (owner line (3) of item 107):**
  a marker whose object is present but damaged no longer heals itself (it was rewritten before; now every follow of that writer's root and every root-lane marker write refuses until the ref is removed by hand), and where git is broken in the repository the three sites throw `repositoryStateTooLarge` where they threw a `GitError` (item 105). The guard refuses no repository git treats as healthy (the closure audit's table of eight honest states). **Proof rows:** `r10-wd-6`, `r10-wd-6-bound`, `r10-wd-7`, `r10fb-1` to `-3` and `r10-fd-1` (Linux and Mac; `r10-fd-1` bites where git fails the listing on the plant, true on all four gits, and the test does not record which branch ran), and `r10fb-5`, a declared pin.
  Switch: `refuseHugeMarker`.

*Rulings and decisions without an H3-D number (continued: round 6l, the 6l correction, package round 10).* As above, kept for the owner to overturn.
- **Round 6l was ruled the last fix round of landing 1** (the supervisor, 2026-11-26): one or two writers, the size-bound class closed as a table, and this document states that the table is not a completeness proof. It was kept: the correction inside it (the third pattern, the wording, the parity suite) is not a new round, and no fix round follows; what remains is stated in section 10.
- **The index-line pattern is hardening, kept although the measurement refuted the hole** (the supervisor, after facts F5): the scan is widened unconditionally, a pin test is added so that a change of git is seen, and nothing is claimed of a live hole; RL-3 (volumes) is a stated limit.
- **Round 6l's smaller items** (the brief; no number): RK3-1 (`aLockedSourceIsCopiedAndLeavesNothing` now runs under an injected `EIO`, so reaching the clone loop fails the test; the seam is split: `testCloneSkipsSourceCheck` skips only the check before the clone and `testCloneIgnoresSourceFlags` both, unchanged; the new `aLockedCloneFoundAfterTheCheckIsDiscarded`); RK3-2 (the backstop clears only the lock bits; no test, it needs root); **RK3-3** (a cancelled move or End Rebase says the product's existing words "the operation was cancelled", **not "canceled"** as the brief and the first pass of this document put it: the phrase is Z6i-8's, and the move flow's own spelling is "canceled", an owner wording nit);
  RK3-4 (the Cocoa half of `aPromotionErrorIsNotDumpedInAMoveBanner` under `#if os(macOS)`); RK2-5 (a SIGTERM proof); RK2-6 (start-time identity in the tests' cleanup); the Linux errno test fix of `aCloneTheVolumeRefusesFallsBackToTheLoop` (a duplicated file name when two errno values are equal on Linux); the carried-fold test gained four true and two false rows for the Todhri pairs and the dotless ı. **Class-T changes** (every expectation kept): `aLockedSourceIsCopiedAndLeavesNothing`, `aPromotionErrorIsNotDumpedInAMoveBanner`, `aCloneTheVolumeRefusesFallsBackToTheLoop`; the seven-case end-to-end test is unchanged and still says `reason=prefix`.
  Stated as limits instead of fixes: RK1-2, RK1-5, RK2-7 and RK3-5 to RK3-8 (item 80).
- **The two reflog bounds of the package apply only to the main git directory and the call's own worktree** (the supervisor, on RR1-2, 2026-11-26): parity with the app; the owner is told (line (4) of item 107) that this narrows Q-A7's "every admin folder".
- **The parity test file may use a test-only `@testable import HydrangeaCore` for exactly three task-locals** (the supervisor, 2026-11-26, "option A"): so that the package never lists the real user's git configuration; every row where the package side reaches a profiled git call runs inside them. Had `r10SdkScope` not compiled, P5 would have become a named pin of the app side and the package legs of P1 to P4 would have needed an empty `GIT_CONFIG_GLOBAL` and `HOME` for the whole test process. It compiled.
- **The marker guard fails closed unconditionally** (the supervisor, on RR4-1; the origin of H3-D243), with no separate review of that one-line fix: the closure audit read it adversarially (its part 1 found the delta clean and added the owner lines RA-1 and RA-2).
- **Scope grants of round 10:** FA's widening (`checkCommonDirectoryChildren(ownAdmin:)` and one call line), WB's two additions in `GitRunner.swift` (the `drains:` argument and doc comments), WD's change of one round-9 expectation and the Q-A6 flip, each as an expectation changed by an owner-approved decision. **Order of work** (Q-E3, the supervisor): package writers while the app's final pass used the Mac; WAPP and the integration after it.
- **The Linux class-F test** `theRootLanesFilesMoveTheAppliedMarkerAndItCarriesTheFloor` was not fixed (an existing test, outside the round; item 106).
- **The Linux hook difference is a stated limit of this landing** (the supervisor, at the final pass): reported (H3-D242, item 82), not fixed; the measured remedy is the first work of a Linux round.
- **The owner's answers of 2026-11-26 on package round 10:** recorded above (Q-A1 to Q-A13 with their defaults, Q-B, Q-C "keep it manual for now", Q-D); not asked, defaults taken: Q-E1 to Q-E3.
- **The `Package.resolved` question** (the owner's answer of 2026-11-25: the commit restores the file of `5e904feae9`; `dev` has since added the Sparkle pin back, so the question is re-checked at commit time) is answered: the owner answered on 2026-11-25 to restore the pin, `dev` has since got the pin back through another session's merge, and the file is not part of this landing's commits (the frozen final source holds no `Package.resolved`, and the final Linux worker restored the copy's root file to its original bytes).

**The table the final pass runs (from the preparation report; the figures come back in the block below).** 417 rows in all: by round, 6h 163 (138 to run, 24 standing, 1 dropped), 6i 98 (94 to run, 3 standing, 1 drill), 6j 81 (80 to run, 1 dropped), 6k 34 (32 to run, 1 dropped, 1 restated), 6l 22 (19 to run, 3 pins), 6l correction 4 (3 to run, 1 pin), package round 10's rows on the app side 15 (the parity rows); in all **381 to run, 27 standing, 3 dropped (`k-m8`, dead code; `j-hook-timeout` into `k-hook-race`; `i8-pa` into `i-routes`), 1 restated (`k-lock-noclone` as `k-lock-noclone-l`), 1 drill (`k-term`), 4 pins (`l-pin-largepatch`, `l-pin-honest`, `l-pin-seam`, `l2-index-pin`)**; the 381 were all found to apply once at the final ref; no row is Linux-only. The package's own 73 lines are in the package round's paragraph above and were run in its integration.

**FINAL PASS OF LANDING 1 (2026-11-26): FIGURES FILLED.** (Written by the final-record worker from the reports of the two proof halves, of the whole-suite run, of the freeze, of the final Linux pass and of package round 10's second Mac integration; nothing was built or run to write it, and a figure that no report holds is not here.)
- proof table: 417 rows (381 to run, 27 standing, 3 dropped, 1 restated, 1 drill, 4 pins); **result of half A: 194 of 197 rows FAIL their tests as required, 3 do not bite, 0 not run** (first Mac copy; 5 baselines and 45 proof groups, 50 builds in 2 h 17 min, every build exit 0, then two retries; 195 of 195 files restored and the whole copy found equal to the staging after A05, A15, A25, A35, A45 and at the end; every baseline with nothing reverted green); **result of half B: 183 of 184 rows FAIL as required, 1 does not bite, 0 not run** (second Mac copy; 4 baselines, 41 groups and the extra group X01, 46 builds, 2 h 21 min for the chain, no stall, no build failure; each of the 15 parity rows `r10-wapp-*` fails on the REVERTED SIDE only, so the app half and the package half of every parity row are shown to be separate checks); **in total 377 of 381 rows bite** (194 + 183), and **4 do not**: `k-mcp`, `k-mcp-actor`, `j-remotes-label` and `w5-main`. **Re-run alone, after the two halves:** `k-mcp` and `k-mcp-actor` each ran in a build of their own (the groups that shared a build with them held no row that touches the same read: the only row of `k-mcp`'s group in `HostWriteSafety.swift` was `k-askbuild`, which edits `needsConfirmation`, and `k-nonblock` in `k-mcp-actor`'s group edits the small-file reader's open, but the `k-mcp-actor` revert makes the resolver call `Data(contentsOf:)` directly and never goes through that reader; neither group held `j-stat-first*` or `k-fifo-source`): **neither bites alone either** (`aFifoMCPJSONDoesNotBlockTheResolver` passed after 5.240 s and `theResolverUsesTheSafeReader` after 5.215 s, with the revert applied), so the count stays 377 of 381 and the masking suspicion is closed for both.
  **Rows that do not bite, each with its reason:**
  1. `k-mcp` (A06) and `k-mcp-actor` (A11) pass under their reverts, alone as well as in their groups: `Data(contentsOf:)` of an unwritten named pipe returns at once on macOS 27.2 (the standing explanation since rounds 6i and 6j; no separate probe confirmed it, the passing runs are consistent with it), so no reader is left blocked in `open`; the tests' only witness is a watchdog that opens the pipe `O_WRONLY|O_NONBLOCK` 5 s later, which fails with ENXIO when no reader is there, so `fired` stays false (that wait is why each test takes about 5.2 s); the other expectations hold under the revert too (the configs come back empty, and the M63 warning comes from a separate safe read that the reverted reader does not touch). Class (i), stated. A test that bit would have to keep a reader blocked in the read when the watchdog opens, or check that the default reader is `defaultFileReader` (for example with a symbolic link in an agent root: the reverted read follows the link and imports the server); none was written.
  2. `j-remotes-label` (A18) passes: the reverted arm of `gitRemoteErrorMessage` is a redundant second defence, because `GitError.description` (`HostGitTypes.swift:2173`, M83) already answers `HostGitRefusal.gitWordsLabel(trimmed stderr)` for `.commandFailed`; that second defence is proven by row `i-giterror` (B02: `noGitErrorShowsItsCommand` bites).
  3. `w5-main` (B25) passes: the removed filter `canonical(path) != mainCheckout` is redundant on macOS, because the loop's next guard (`WorktreeFolders.open` and `fstatat(.git)`) skips the project folder anyway (the plan's standing explanation; the filter would matter only where that guard is absent).
  **Two definitions had to be corrected** (a defect of the stored revert, not of the code or the tests; the corrected rows bite): `i-hook` (A02) first passed because its edit sat in the `#if os(Windows)` branch of `NvrsionTrunk.swift` (line 2372); the POSIX form `i-hook-posix` (the guarded line at :2389 replaced by `kept.append(contentsOf: buffer[0..<count])`) bites at `HostGitCallSitesRoundSixITests.swift:638` and `:660`; `j-wbjournal-spell` (A07) first passed because the definition kept an early `AgentWritableFolders.contains(dataRoot.path…)` check that answers `nil` for the not-yet-existing exposed data root, and the corrected `j-wbjournal-spell-b` (round 6h's body: early check removed, one `isInsideAgentWritableRoot(canonical)` after the folder is made) bites at `GitRunnerRoundSixJTests.swift:233` and `:234`. Half B found the same defect for `j-copydir-spell` (B05; the corrected `j-copydir-spell-b` bites at `:219` and `:220`). A scan of every half-A diff for an edit inside an inactive `#if os(Windows|Linux)` or `#else` branch found only `i-hook`.
  **A row masked by its build group:** `k-mcp-link` (B07) passed in its group and FAILS when run alone (X01: `aLinkedMCPJSONInAnAgentFolderIsNotImported`, `MCPConfigRoundSixIKTests.swift:69` and `:70`): the group also held `j-stat-first-follow`, whose removal of the `fstatat` and `S_IFREG` guard makes every read with `finalLinkAllowed: true` fail the later identity check as `.notPlain`, so the link is refused whatever `k-mcp-link` does. The plan's grouping rule ("two units never share a build when their tests overlap") did not see this, because the tests differ and only the read path is shared; **a row that does not bite is therefore re-run alone before it is believed.** (The half-B report asked for the same pairing to be looked at around `k-mcp`, `k-mcp-actor`, `k-nonblock`, `k-fifo-source` and `j-stat-first` in half A; it was: `k-mcp` and `k-mcp-actor` were re-run alone and still do not bite, see above.) **Partial bites, as the plan stated them:** `k-detect` bites through its size leg only (`aHugeManifestIsSkipped`, `BuildRunRoundSixIKTests.swift:120`; its FIFO leg passes for the macOS reason above); `h-walk` bites with `maxHeld = 100` (`GitRunnerRoundSixHTests.swift:62`); `h-refresh` bites and then traps on `items[0]`. **First real runs:** `i-bundle`, `i-looseref`, `i-looseref-walk` and `i-clonecatch` (not provable at round 6d) all bite.
- whole app suite at the final state: **one process on the Mac, 07:19 to 08:23, `exit=1`, 3,831 s (Swift Testing's own time 3,808.8 s): 6,598 Swift Testing tests in 684 suites, "failed with 2 issues (including 1 known issue)"; XCTest 136 tests with 0 failures.** The one failure is environmental and deterministic: `ClaudeStepBoundaryTests.stepResumeIsRefusedWhenOffAndFailsTypedWhenOn` (`ClaudeStepBoundaryTests.swift:164`, "The file hooks.log couldn't be opened"; the fixture `scripts/spikes/claude-midturn-resume/results/h-predefer2/hooks.log` is git-ignored by `*.log` and is in no checkout; the same failure, E33, as in rounds 4b, 6b and 6c; alone it fails 5 of 5 times, identically; not caused by this landing). The known issue: `Hydrangea node override gate / nodeOverrideGateBoundsTheWaitAndNamesTheHolder` (`Support.swift:410`; passes with one known issue, as in round 6c's run). 19 tests were skipped, none a failure (the report names a frozen-test file that is absent, four inactive-Mac tests, five tests of case-sensitive or other-normal-form volumes and six other environment-bound ones). The materialization intermittent (`aTransientReceiverRefusalIsReAttemptedByTheNodeAndLands`, item 109) passed in this run. **Against the last whole-suite run (integration 6c, round 6h, 2026-11-24: 6,301 tests in 628 suites, 3,204 s, one failure, the same E33, one known issue, XCTest 136 with 0 failures): +297 tests and +56 suites, and the 56 are exactly the suites of the 31 new test files; those files hold 293 tests, so 4 of the 297 are tests that older files gained (the report does not say which); XCTest, the failure and the known issue are unchanged; the run is 19 percent longer (3,809 s against 3,204 s: more tests, the git-heavy parity suite alone takes about 48 s, and half A's build ran on the other copy at the same time).**
- new suites five times: **31 new app test files, 56 suites, 293 tests, each file run five times: 155 runs of 155 ended `exit=0`, every file passed 5 of 5, no issue recorded, no skip, and all five rounds were identical (293 tests each).** The files are those of rounds 6i to 6l and package round 10's parity suite (`HostGitPackageParityRoundTenTests`: 5 tests in 1 suite, about 47 s); two files' summary lines were cut by interleaved output and were counted from their own logs. At the freeze, before the proof pass, the parity suite and the 6l files had already run 5 of 5 each, with the `SixJ`, `SixK` and `RunnerI` suites once (15 of 15 green).
- final built ref: **`refs/nucleic-recovery/h3-int-final-built` = `ee0e062bea`, made after the whole-suite run and the five-times runs; its tree (`d6c1f4b898…`) is the tree of `refs/nucleic-recovery/h3-final-source` = `6abe5ca6e3`**, the frozen source (121 files against `HEAD` `ca57f05cb6`, +25,542 and −1,088, only `Sources`, `Tests`, `hydrangea/Sources`, `hydrangea/Tests` and `hydrangea/Plugins`; the package aggregate is `95c8c080…179d`); both have the parent `ca57f05cb6`. Before the ref was made, all 2,568 files of those paths were compared one by one with the frozen source: the worktree, the second staging and the Mac copy equal it. The proof table was prepared on `h3-6l2-compiled` and `h3-sdk-r10-mac1` and run on the frozen source, which differs from them by three files (+16/−5), all three built and run at the freeze.
  **Linux and musl (the final Linux pass: an aarch64 container, Swift 6.3.3):** `nucleicd` builds on glibc (603 s); four static musl builds link statically (aarch64 and x86_64, debug and release); the musl probe passes and its revert bites; the package's suites ran on three gits (2.39.5, 2.47.3, 2.56.1) in package round 10's Linux pass. The full record, with sizes, hashes and the by-hand commands, is in section 9 under H3-D238 ("The record at the final state"); the Linux-only hook difference is item 82. **What did not run:** `nucleicd` was never executed (any architecture); no test suite on musl (item 91); the proof rows ran on one git per platform (Apple 2.54.0 on the Mac, 2.47.3 for the Linux rows); nothing on Windows; the owner's drills by hand (the preparation report's step 5: D-T1 with `k-term`, D-BR, D-ER, D-CARRY, D-CONV, D-COPY, D-EDIT, D-HOOK, the 6i drills D-T2, D-SP1, D-MF8 and D-DS, and part K's D1 to D5). **The package, from its second Mac integration (ref `h3-sdk-r10-verified` = `8f03c0bd5d`, aggregate `95c8c080…179d`):** the whole package, 6,992 Swift Testing tests in 705 suites with its two known environmental issues (S1 `anElapsedBudgetRefusalRetriesWithoutARefChange`, F7 `HydrangeaPersistenceStartupGateTests`), XCTest 43 with 0 failures; 68 of 69 reverts bite on the Mac (the one that does not, `r10fa-2e`, is a declared pin on a folding volume) and 20 of 20 on Linux; the gates are unchanged (convergence 553 PASS and 0 DRIFT, ABI 545 of 545, purity 186 hits with 8 unclassified and 0 stale, fixture digest `bf006cc5…c491`).
- commit: code committed as `23408b4440` and documentation as `41be963ada` on the session branch (17:47 on 2026-11-26 by the Mac's clock, recorded as 2026-11-27 in UTC); **landed on LOCAL `dev` by the app's own squash `206e5cfa77`, "Merge nucleic/humble-river-wren-of38 into dev", on 2026-11-26 (17:53 by the Mac's clock), after the app's automatic pre-land commit `f5c6dbf37f`; another session then landed on top as `78bd22c48f`; local `dev` is ahead of `origin/dev` and has NOT been pushed** (the owner chose two commits on the session branch: the code exactly as tested, then this documentation; the root `Package.resolved` is in neither); the frozen state is `refs/nucleic-recovery/h3-final-source` (`6abe5ca6e3`), and the code commit holds exactly its tree for `Sources`, `Tests`, `hydrangea/Sources`, `hydrangea/Tests` and `hydrangea/Plugins` (the squash differs from it by the two fixtures named in the paragraph below); see the tracker (`HYDRANGEA_PLATFORM_PLAN.md`, the entry of H3 landing 1). **Gaps the second pass listed, closed here:** (1) **`Package.resolved`:** the owner answered on 2026-11-25 "restore the pin" (the Sparkle pin that `dev`'s commit `c9f3c00294` had dropped); `dev` has since got the pin back through another session's merge, so the file is NOT part of this landing's commit (the frozen source holds none), and the last bullet of the list "Rulings and decisions without an H3-D number (continued: round 6l, the 6l correction, package round 10)" above, which says that the question is "not answered in the notes", is superseded by this sentence. A Linux SwiftPM run rewrites the root `Package.resolved` without that pin; that drift must never be committed. (2) **The app's flag `nucleic.convergence.implicitLocks` is not turned on by this landing:** package round 10 (H3-D235) only removes the reason it had to stay off (HW-S4, the parked-edit Discard by path); turning it on is a separate decision (item 102). (3) **The takers of the limits that the second pass left without one** are written at items 74, 79 and 80 of section 10.

**Landing incident of 2026-11-26 and 2026-11-29 (written 2026-11-29, rewritten 2026-11-30 with the real cause).** Both automatic landings of this branch dropped the same two test fixtures, `hydrangea/Tests/HydrangeaPluginClaudeTests/Fixtures/claude-midturn-resume/h-predefer2/hooks.log` (3 lines) and `.../r-D2-diffnew-rewrite/hooks.log` (7 lines). The first landing lost them in the automatic pre-land commit `f5c6dbf37f` ("Nucleic: Hydrangea Conversion 2"), which the squash `206e5cfa77` carried onto `dev` (2026-11-26). They were restored on the branch (`9403149ca7`), and the second landing deleted them again in the automatic commit `9a61473a7d`, which the squash `9f9694b63f` carried onto `dev` (2026-11-29, parent `78bd22c48f`). On a fresh clone of `dev`, seven `ClaudeStepBoundaryTests` of the package fail without them. **The real cause (reproduced in throwaway repositories on 2026-11-30):** the app lands a session's branch on local `dev` by itself ("autoship") each time a turn completes. Autoship's commit step, `WorktreeManager.finalizeForShip`, stages everything with `add -A` and then removes from the commit every file the branch ADDS, relative to its merge base with `dev`, whose NAME the rule set `ShipExclusion` rejects; `.log` is on that list. A file the agent has committed under such a name is therefore deleted from the branch, by design (the code says "One the agent committed leaves the branch"). At the second landing `dev` had lost the fixtures at the first, so the restored files counted as additions against the merge base and the rule sent them out again; the `.gitignore` plays no part in that rule. The source at the branch head has the same rule, so rebuilding the app does not change it. A manual Integrate has no such step and would have kept them. **What was wrong in the first explanation (written 2026-11-29):** it named the worktree's real git index, which was EMPTY ONCE, for some minutes (17:46 to at least 17:50 on 2026-11-26), with `add -A` into an empty index skipping the ignored files (the two files were tracked only because `11376906a2` force-added them: the root `.gitignore` rule `*.log` ignores them). That is true for the first landing only. At the second landing the index was not empty (832,137 bytes) and `add -A` did add the files; the exclusion rule then removed them. So the `.gitignore` exception added on 2026-11-28 on the owner's word (`!hydrangea/Tests/HydrangeaPluginClaudeTests/Fixtures/**/hooks.log`, after the `*.log` rule) could not help, and it is removed again by the repair. **Repair:** the two fixtures are renamed `hooks.log.txt`, content unchanged (blobs `00beb3e0ac` and `54a3a57cce`), the one package test file `ClaudeStepBoundaryTests.swift` reads the new names, and the exception is gone from `.gitignore`: commit `cb25857490` on the session branch. Verified on the build Mac: the package builds, `HydrangeaPluginClaudeTests` passes 245 of 245, `ClaudeStepBoundaryTests` passes 15 of 15 in each of three runs, and with one renamed file moved aside 7 of 15 fail. `hooks.log.txt` passes every rule of `ShipExclusion`, so the next landing keeps the files and they reach `dev` with it. The scripts of `scripts/spikes/claude-midturn-resume` still write `hooks.log` in new captures; a capture added as a fixture needs the same rename. **What else the same rule would drop** (a file the branch adds relative to `dev`, committed or not): the extensions `.log`, `.pem`, `.p12`, `.pfx`, `.o`, `.class`, `.pyc`, `.pyo`, `.swp`, `.swo`; the names `.DS_Store`, `.netrc` and private-key style names such as `id_rsa`; `.env` and `.env.*` (not the template suffixes); names ending in `~`; anything under a generated-output folder (`.build`, `DerivedData`, `node_modules`, `__pycache__` and the like); and files over 50 MB without LFS. In the history only these two losses were found (36 automatic commits since 2026-10-13; only these two delete anything); `dev` tracks no file with an excluded name. Whether the landing step should silently delete what an agent deliberately committed is a design question for the owner (options: do not keep out a path `dev` once tracked; honour a `.gitignore` re-include rule; apply the exclusion only to paths not in HEAD and refuse or ship committed ones); there is no decision yet. The app's own test `Tests/NucleicCoreTests/ClaudeStepBoundaryTests.swift` fails on every machine for the same class of reason: it reads a `.log` fixture under `scripts/spikes/` that is in no checkout. **The empty index of 2026-11-26 is a separate defect** (it explains the loss at the first landing only): the app's automatic commit stages into a copy of the real index, and the emptying itself is most probably a race between an agent's `git add` in the container and the app's snapshot step (`git write-tree` on the real index, which ran about once a second because 122 chats shared the worktree; the cadence per chat is 20 s); that is suspected from the code, the size of the file (65 bytes) and the timeline, not reproduced. The hardening rounds 6a to 6l are not involved. **No other tracked-but-ignored file exists** (`git ls-files -ci --exclude-standard` is empty on the branch and on `dev`). **Next:** the index defect gets its own small round BEFORE landing 1b, in the next turn (the snapshot step stops writing the real index; an empty staged tree beside a full work tree is treated as "index unavailable"); after it the owner rebuilds the app.

## 10. Open points and what I am unsure about

**Open after H3 (both landings and option R):**
1. **The race on automatic writes** (3.9.6): under the recommended answer to question h there is none, because no call that can
   run a program reads repository config (3.12). Under alternative b or c, as first written: a background process can get a filter,
   merge driver, `lfs.extension.*` or `lfs.customtransfer.*`, or a future key past landing 2's check once, which is arbitrary code on
   the Mac; it is detected afterwards.
2. **Two gits in one app.** On a Finder launch the app runner finds Apple's git and the SDK runner usually Homebrew's, as today
   (3.4; the comment at `AppStore.swift:4445` that says otherwise is wrong on POSIX). With the profile the difference no longer
   matters for hooks; it can still matter for repository features (reftable needs 2.45 or later). Choosing one git for both runners
   is a separate decision.
3. **A newer git** (above the ceiling) could read a new program-naming file from the admin directory or the common directory, which
   no profile foresees; and could add hook events (`master` adds `receive-report`), which matter only for pin row b, now a second line.
   A release that raises the ceiling must re-read githooks(5) and git's documentation of the files read from `GIT_DIR` and
   `GIT_COMMON_DIR`. `extensions.objectStorage` on `master` is the first concrete case; `GIT_OBJECT_DIRECTORY` (3.6.4) covers it
   (chain 30).
4. **Refs follow the `commondir` file; directories can be swapped for links** (3.5.4): writes of ref files into a directory the
   agent chooses, or of objects and refs into another repository of the user's, in a window of milliseconds. Data only; detected;
   closed by G3. **And of the work tree `W`** (second critic, M3): an `add -A` in the window copies the link target's files, from any
   directory the user can read, into objects the agent can read. Confidentiality; detected for app calls (the commit is skipped and
   the repository quarantined), not detected for snapshots; closed by G5.
5. **F3:** planted settings still fire in the user's own git, prompt and editor; the user's checkout and build files are writable.
6. **Per-session container creation** mounts `rootPath` and the worktree base by path; a root nested inside another container's
   mount could be swapped before the share is made. Handed to H2 (S7).
7. **Windows** is unproven: `core.unsetEnvVars`, the hooks directory, Git for Windows' owner check through WSL.
8. **W2 against landing 2.** Settled by step 0's revision: W2 is built in landing 1 in place of landing 2's check, the owner
   having answered question h at option a (8.3, 2026-11-16).
9. **`hydrangead`:** no host git runs where a session is mounted today; tenancy T7 brings `GitRunner` into the daemon and must bring
   these rules (the SDK copy covers the pins and the structural pointer rule, not landing 2's check). The daemon's client-chosen
   `workdir` is a tenancy issue.
10. **Reclaim** still trusts the admin directories' back-links through `GitOperationSafety.registeredAdminDirectory`; the location
    rule now checks the explicit `--git-dir` it produces, but `worktree remove` can still be aimed at a wrong admin directory by a
    swapped back-link (data, not execution).
11. **Drivers the user defined globally** (for example `filter.nbstripout`) run on agent-written content when an agent's attribute
    names them. Under the profile they are carried into `S/global` for every call (H3-D62), so they run for the turn-end reads too,
    which option R as first written did not do; they are the user's own programs from files outside every agent-writable root, and
    the agent chooses only which file they read.
12. **A per-session Control project** (one that does not use the shared container) loses `linux_container` while its root lies
    inside the control base (step 4 of 3.8 refuses a nested root). Rare; recorded so that nobody mistakes it for a bug.
13. **URL-scoped cookie writes** (chain 14): closed in landing 1 by the profile under question h's recommended answer, the inert
    queries' lazy fetch included (third review); under alternatives b and c they stay open until landing 2, and racily after it: a
    file overwrite with cookie lines, or a client key or CA file of the agent's choosing, not a program run.
14. **The index entry outside the work tree** (chain 22) is closed by part K0 in landing 1 (owner answer f); listed here only
    because no later stage would have closed it.
15. **A submodule's clean filter through `commit` with nothing to commit** (chain 23): pin a17 stops it by default; the per-name
    `submodule.<name>.ignore=none` in the repository's config is not carried into the profile, but the same key in the work tree's
    `.gitmodules` still beats the pin. **Third review:** the `commit` form is closed in landing 1 (the runner never spawns `commit`
    with nothing staged, 3.12.4); the `stash push` form is closed when the index holds no gitlink, and with one it is refused (M14), as the owner decided in question i (option a, 2026-11-16).
    **Step 0b:** the third review's `commit` closure covered only commits with no pathspec, and nvrsion's per-edit commit names its
    paths, so it stayed open (V); it is closed by `--allow-empty` after the runner's pre-check (H3-D89), and the `worktree remove`
    form by running only `--force` (H3-D90; 8.4). Every form of chain 23 the app can reach is now closed.
16. **Merge drivers in `merge-tree`** (chain 24): closed by the profile.
17. **Quarantine does not stop the SDK in landing 1:** snapshots and convergence of a quarantined repository continue until landing
    2's data-source gate (part N, the whole of landing 2 under question h's recommended answer); in the profile they run nothing a
    repository names, so what continues is data work in a repository where a swap was seen.
18. **Projects never sandboxed keep their own programs** (owner answer e7): their repository-local `core.sshCommand`, credential
    helpers and signing programs run on the app's pushes and commits, as today (through `S`, H3-D61). Accepted by the owner: no
    container writes those repositories, and their agents already run on the host. A sandbox switched on later ends the exemption for
    good.
19. **Explicit actions run no repository hooks** (owner answer a): lint and format hooks do not run on ships from Nucleic, and
    repositories that need git-crypt, nbstripout or their own merge driver cannot commit the covered files from the app until H3-1
    (from landing 1 under question h's recommended answer; after landing 2 as first written).
20. **Honest losses under the profile** (3.12.2, completed by the third review): repositories with their own filters cannot stage
    or check out changed or needed covered files from the app until H3-1 (counts run on raw content); their own merge drivers and
    `branch.<b>.mergeOptions` fall back to git's merge; a per-repository `http.*` setting is ignored, and a partial clone with one, or
    with a folder promisor, refuses work-tree writes (M13); a Git LFS server that is a folder on this Mac gets no push (M6's variant);
    an ignore or attributes file in another sandboxed folder stops commits
    (M11b); a link inside `.git` or an unknown extension stops every app call; keys only reachable through an include, or not on the
    carried list, take git's default. From step 0b: a per-remote proxy is not used, pushes are not signed, a repository-local fsck
    setting is not applied (H3-D93, H3-D94); a chat worktree whose only changes are inside a submodule is removed with them when the
    app removes it (H3-D90; 8.4).
21. **Windows' git is whatever is on `Path`** today; the Windows port plan's bundled MinGit is not in the tree. With the profile the
    version does not matter for hooks; Windows itself stays unproven (7).
22. **Notes of the second critic, kept open** (third review): in the plain location `config` and `rev-parse` still follow
    `include.path`, so a FIFO there stalls an inert query until the runner's timeout (denial of service); the user's global
    `transfer.fsckObjects` and `fetch.fsckObjects` were not on the carried list, so app fetches skipped the user's integrity check
    (**decided after step 0b**, H3-D94: they and `fetch.fsck.*` are carried from the user's system and global files only); on Linux the SDK's fallback root `/tmp/hydrangea-host-git-<uid>` can be pre-created
    by another user, which the owner check turns into a refusal (denial of service only).
23. **Lane clean-up in the SDK read an admin directory's path from a lane's `.git` file and removed it recursively** (found while
    placing the third review's prune sites; `HydrangeaNodeLanes.removeStagedTree`, `HydrangeaLaneAdoption.detach`): part R8 replaces
    it with `HostGitSDKWorktreeAdmin.removeAdminDirectory`, which accepts one component under `<C>/worktrees`. **Step 0b found four
    more** (3.12.4): `GitPromotionSafety.removeWorkspace` (`GitPromotionSafety.swift:762`, an admin directory matched by agent-written
    back-links; part R7), `LaneWorktree.dropStaleEntries` (`LaneWorktree.swift:189`) and `LaneWorktree.unlink` (`:200`) (part R8), and
    one by-path **write**, `LaneWorktree.pointAdmin` (336-340, from `clearMovingLock` at 157 and `move` at 143), which wrote
    `<admin>/gitdir` where `admin` came from the lane's `.git` file with no registry check (part R8, `HostGitSDKWorktreeAdmin.writeGitdir`).

**Open before the freeze** (found by the check of step 0b's revision, 2026-11-16; none settled by step 0b's report or the plan; the
supervisor decides each at the freeze, and none needs the owner). **All four decided on 2026-11-16, each as recommended (H3-D98 to
H3-D101); each point's text is kept as it was put:**
24. **DECIDED, H3-D98 (as recommended).** **Which admin-directory name is hashed, on a case-insensitive file system.** `S = P/wt-<hash of the name>` takes the name from
    the location's admin directory (`HostGitLocation.gitDirectory`, from the worktree's `.git` pointer), while the sweep hashes the
    names it lists in `<C>/worktrees`. On APFS (case-insensitive by default) a pointer naming `<C>/worktrees/Foo` reaches an entry
    listed as `foo`; if the two names differ in case, the sweep removes the live `S` at every build and the call's `S` is rebuilt at
    every call (no program runs, but the profile thrashes). Recommended: the builder takes the name from the `<C>/worktrees` listing,
    the entry whose identity equals `HostGitLocationIdentity.admin`, for both the name and the sweep; R1's
    `profilePerGitDirectoryNamesAndLinks` adds a case-differing pointer. Not probed.
25. **DECIDED, H3-D99 (as recommended; part R1).** **Per-repository folders of a common directory the app no longer records.** The sweep runs inside one `P`; nothing removes a
    whole `P` when its `C` stops being recorded: after a safe-move (`C` changes, so `P`'s hash changes), a project removal, or a
    relocation. Disk only (a few kilobytes per worktree; no call uses an `S` whose `C` is not recorded, because 3.5.1 refuses the
    location). Recommended: at launch, under each actor, remove every `<dataRoot>/host-git/<h>` (and the SDK root's) whose `h` is no
    recorded common directory's hash, by the same descriptor removal; about 0.1 day in R1. (Amended by H3-D117: the SDK root's
    folders are left alone; see 10.28.) Related: `S/global` is derived once per
    common directory (3.6.5), so the user's `includeIf "gitdir:…"` sections are evaluated for `C`, not for a linked worktree's admin
    directory; a user pattern that matches only an admin directory's path would differ from plain git (data keys only).
26. **DECIDED, H3-D100 (as recommended; part R8, +0.25, now in 5.7's sizes).** **`LaneWorktree`'s `locked` files, created and removed by path in an admin directory read from a lane's `.git` file** (C, at
    the tree of this check): `move` creates `<admin>/locked` (130-136) and removes it in its `defer`; `clearMovingLock` (158),
    `remove` (169, 175) and `unlock` (298) remove it; `admin` comes from `adminDirectory(of:)`, the lane's `.git` content, with no
    registry check (only `unlink` checks `isRegistryEntry`). `FileManager.removeItem` removes a directory recursively, so a lane
    `.git` naming any folder of the user's that holds an entry called `locked` loses that entry, and `move` can create a file
    `locked` in any folder the user can write. Neither step 0b's report nor the plan lists these five sites; they are the same kind
    as `pointAdmin`. Recommended: part R8 takes them, through two more `HostGitSDKWorktreeAdmin` functions (create and remove `locked`
    only in a direct child of a checked `<C>/worktrees`, by descriptor), about +0.25 to R8 (now in 5.7's sizes).
27. **DECIDED, H3-D101 (the loss is accepted and stated; no size).** **The e7 exemption and a worktree's own `config.worktree`.** For an exempt location `S/config` carries the repository's ssh,
    credential and signing keys from `<C>/config` (3.6.6); a never-sandboxed project that keeps such keys in a linked worktree's
    `config.worktree` (with `extensions.worktreeConfig`) does not get them in that worktree's app calls. Honest loss only, no
    security effect. Recommended: `config.worktree-carried` also takes the e7 keys for an exempt location, or 3.6.6 states the loss.
28. **OPEN (2026-11-16), from H3-D117. SDK profile folders of repositories no longer used stay on disk** (`<dataRoot>/host-git/sdk/<hash>`:
    a config file and a few links each). The app's launch sweep does not touch them: it does not know which are in use, and the two
    sides are not known to derive a repository's hash from the same canonical path. Not built in landing 1. Options for landing 2
    or later: a sweep on the SDK's side (it knows its own folders in use and its own hash), or making the two sides derive the hash
    from one canonical path so the app's sweep can take the SDK root under the same lock. No size; disk only.

**Open after the dispatch check** (2026-11-16): **none.** Every item of the check's two lists is settled (H3-D102 to H3-D116, and the
corrections in place). Three things are known only later, by design: whether the stubs compile as written (wave 0's Mac compile), the
fixture's counts (part R6), and Apple's git for drills O27 to O31 (the owner's; none gates the freeze, H3-D110). One touches what the
owner was told: landing 1 is 54.20 engineer-days against the 53.10 of his answer 8.4 (3) (H3-D116).

**Not closed after round 6k: the stated limits, as built (2026-11-26).** This list is the union of the round 6i plan's section 9, the round 6j plan's section 7 (L7-1 to L7-16), the round 6k plan's
section 7 (L8-1 to L8-18) and the limits that the closure audit of 6k found true of the code and recorded in no plan; each names who takes it. It continues the numbering above. **Rounds 6i to 6k are on the
session branch only (not committed, not merged); round 6l, the 6l correction and package round 10 (second as-built pass, 2026-11-26) closed or changed some of these: see the paragraph "Closed by app round 6l, the 6l correction and package round 10" below, the corrections made in place to items 33, 44, 45, 53, 57 and 70, and the new items 73 to 112.** The honest losses of each round are
stated where the decision is (H3-D175, D176, D178, D179, D180, D190, D193, D201, D214, D218, D219, D224).

*Closed since the lists above and since the plans of 6i and 6j (named in one line each).* A host-run project's moved worktree gets M68 (6j's honest loss): closed in 6k by H3-D216, which gives a folder outside every
agent-writable folder M96 and a host-run project's hash M68. A6i-2, the carried patch that writes outside the work tree behind a case- or normalisation-twin name (HIGH): closed in 6j by H3-D193 and widened in 6k by
H3-D214, **except two Unicode-16 pairs (item 53)**. The pre-land hook that held `land` for a silent slow program (RJ2-1): closed in 6k by H3-D217. The `copy_artifact` clone that followed a dangling link, and a
locked source's undeletable copy: closed by H3-D198 and H3-D218.
The 6h limit of 3.5.4's last paragraph is H3-D160 (still open, item 29).

**Closed by app round 6l, the 6l correction and package round 10** (second as-built pass, 2026-11-26; one line each, with the decision that closes it; the items stay in this list as they were written, with a note in place where they name round 6l or package round 10 as their taker). **Item 53** (L8-5: the dotless ı merged with i, and the two Unicode-16 letter pairs the fold did not close): CLOSED by H3-D240 (the fold) and H3-D227 (a rule that does not depend on the fold); A6i-2 is closed on git 2.54.0, and the last suspected form, a link made from the `index … 120000` line alone, was refuted by measurement (facts F5; the third scan pattern stays as hardening).
**Item 57, its first part** (L8-4: a foreground program of the hook that did not `exec` can outlive the kill of the shell): CLOSED by H3-D242 on macOS and, by the final pass's measurement, on Linux, where the hook also leads its own group; the rest of item 57 stands (a program that left the group, the cancelled caller, the microsecond pid window, L7-13), and a different Linux difference is item 82. **Item 33** (the size-bound table): extended by H3-D241 (the rebase state of the other worktrees, of the main worktree and of the call's own) and twinned in the package by H3-D229; it **stays "not a completeness proof"** and the class goes away only with landing 1b.
**Item 44, its musl half:** the musl diffs were applied (H3-D238) and the four static builds link (final Linux pass); the CI home stays open, and the owner answered on 2026-11-26 "keep it manual for now" (items 91 and 93). **Item 45** (the package's twins of the app's rules): BUILT by package round 10 (H3-D228 to H3-D239 and H3-D243: Y6i-1, Y6i-4, Y6i-7, X6i-2, S6i-3, the size-bound lists, HW-S4 as H3-D235, P10-5 as H3-D228, the musl diffs, R9-1 to R9-7); what stays open of it is items 83 to 107 and 110 to 112. **Item 70** (the proof table): taken by the final proof pass, whose figures go to the block at the end of section 9.
**Findings of round 6k that round 6l closed:** RK1-1, RK2-2, RK2-3, RK2-5, RK2-6, RK3-1, RK3-3, RK3-4, the Linux errno test bug, RK2-4 on macOS and on Linux (but see item 76), RK1-0 after the measurement of F5; RK3-2 closed without proof (item 78). The sentence above that A6i-2 is closed "except two Unicode-16 pairs (item 53)" is superseded by this paragraph.

*Needs a swap while git runs (AU-1, H3-D160): landing 1b* (`h3-1b-design-draft.md`; the owner decides after 6i, with `h3-1b-comparison.md`).
29. An agent that wins a race during a git call can make git write through a link it swaps in (reflogs, lockfiles, `FETCH_HEAD`, message files): closed by 1b's app-owned admin directory (H3-D160). Takes: landing 1b.
30. The carried patch: a link planted between the app's path walk and git's write (H3-D176) is that race. Takes: landing 1b.
31. The rebase arm and (L7-2) the merge arm: the instant between git's end and the app's check of the chat's or target branch, in which an agent can swap in a commit of its own with the same parents, which the app may then call
    "signed" (H3-D182, H3-D161). Takes: landing 1b.
32. The convert: after the exclusive rename the repair writes by descriptor; a swap during git's own later calls is AU-1. Takes: landing 1b.
33. A file that grows between the resolver's size check and git's read (config, loose refs, reflogs) is bounded only by time. **The resolver's size-bound table (H3-D190, H3-D219) is not a completeness proof**: it lists
    the files that were found and measured to be read whole; round 6l extended it (H3-D241; package twin H3-D229) and the class goes away only with landing 1b.
34. (L7-16) A program that escapes git's process group and keeps git's output pipe open can still hold a non-streaming git call until it exits (pre-existing). Takes: landing 1b (the runner's work).
35. (L8-11) An agent that swaps a link in its own folder at the right instant can make Nucleic open a device file the link names (for example a serial port) before Nucleic refuses it; Nucleic never reads or copies it.
    Takes: landing 1b (`O_NOFOLLOW_ANY`).
36. (L8-10) End Rebase runs in the chat folder Nucleic finds when you confirm; if the list of chats changes between the question and the click, that folder can differ from the one the question named. Takes: landing 1b
    (a re-lookup at the click).
37. (L8-9) When a chat's branch moves while it is being shipped and the set-aside changes cannot be put back at once, Nucleic says nothing was shipped (true) but not that the changes stay set aside and the ship is listed among
    the interrupted git operations. Takes: landing 1b.

*Own landings.*
38. The login written back to the host (HW-S3): adopt only the same account (`account_id`), about 0.5 day. Takes: its own landing.
39. The storage sweep's recursive delete (HW-S7) and the chat and project deletes by path (HW-S5, S6, S8, D-K5; `GitTempObjectSweeper`, HW-S14): one link-free removal helper with the sessions folder held; an orphan `.nucleic-new-…`
    sweep (K1-8, L7-4: if Nucleic is killed in the middle of a `copy_artifact` copy, a hidden file holding part of the approved file stays in the chat's folder, where the agent can see and commit it). Takes: the storage landing.
40. The shared Control container mounts the whole sessions folder: every Control chat can write every chat's storage, transcripts and seeded homes (HW-S12, S13, S15, S18; owner question 12.1 Q5; the owner's answer 5 of
    2026-11-24). Takes: the storage landing (per-session containers for Control chats, or a dedicated homes folder).
41. Paired-device terminals and the remote Build verb (H3-D174, D-K3): a paired device can open and type into a chat's shell on the Mac without the Mac's question, and can start Build on the Mac. Closing: refuse both for a chat whose
    folder is inside (about 0.25 day each), or a confirmation that waits on the Mac (about 1.5 days). Takes: the paired-device round (the owner's answer 6: "a later small round"), with `FilesViewProducer`'s by-path reads.
42. The attachment preview opens a worktree file with `NSWorkspace.open` (HW-S10): open the attachments folder link-free and refuse a non-regular entry (about 0.5 day). Takes: a later polish round (not named in the notes).
43. Windows branches are read, not built (H3-D115); the held-folder files keep the Foundation reads there (K1-9). Takes: the Windows landing.
44. The Linux manifest has no `NucleicCoreTests` target (integration 6d and 6f found it; a probe target runs the pure suites); `nucleicd`'s CI home is the owner's open decision. Takes: the owner; package round 10 for the musl diffs. **[Second pass: the musl diffs were applied by package round 10 (H3-D238) and the static builds link; the owner answered on 2026-11-26 "keep the CI home manual for now"; what stays open is items 91 to 93.]**

*The package's round 10 (nothing under `hydrangea/Sources` changed in rounds 6i to 6k).* 45. The twins of the app's rules: Y6i-1, Y6i-3, Y6i-4, Y6i-7, X6i-2 (P10-5), A6i-2 (the prefix fold and an untracked-link walk where a package path applies agent bytes), S6i-3 and the
full fold of H3-D214 (the package's `HostGitHardening.swift:3197` folds with `lowercased()`), the size-bound lists of H3-D190 and H3-D219; HW-S4 (`discardParkedEdit`, HIGH, the flag `implicitLocks` stays off, D-K6); P10-5
(a public behaviour change of `GitRunner.run`: an owner question); the musl diffs; review r9's R9-1 to R9-7. Takes: package round 10 (plan `h3-sdk-r10-plan.md`). **[Second pass: BUILT by package round 10, H3-D228 to H3-D239 and H3-D243; what stays open of it is items 83 to 107 and 110 to 112.]**

*Stated by the round plans (L7-n of 6j, L8-n of 6k, and the sections of 6i).*
46. (L7-1, X6i-5) A spliced git call counts its output budget on the decoded text and applies what is left to both streams of each later batch, so output that is not UTF-8, or a warning near the end of a large listing, can refuse
    the call early; it never returns a cut answer. Takes: a later polish round (not named in the notes).
47. (L7-3, K1-6) `copy_artifact` opens the source file before it shows its card, so an agent can learn without a card whether a host path exists and is readable, and a path on a network mount is contacted before the card.
    Takes: a later polish round (not named in the notes).
48. (L7-5, K2-6) In a project whose chats run on the Mac without a sandbox, a `.nucleic` folder that is a link the user made is no longer followed for attachments; attaching files there fails with M62 until the link is replaced
    by a folder.
49. (L7-6, S6i-8) The control base and the sessions folder are spelled again at every trust merge, so if one of them (or a missing parent) lies inside a sandboxed project's folder, that project's agent can make it a link and its
    target becomes an agent-writable root for as long as Nucleic runs (fail safe: user projects there lose their exemption). Related: `fullyResolved` adds the target of an agent's link below a root as a new root, which can
    un-exempt a user folder for good.
50. (L7-7, L8-18, CA-6, CA-7, CA-11) Some protections have no failing test and are checked by reading only: the explicit capture limits at `GitOperationJournal` (two reads), `GitPromotionSafety`, `NvrsionTrunk`'s promotion read and
    the chat diff's tracked half; the safe `.mcp.json` read for the global MCP list in Settings; M44a's text when the project list cannot be read; that a standby copy already taken over is not placed again; the post-clone lock
    backstop of H3-D218; the route-key sites `GitRunner.swift` (the `.entryAppeared` site for an `init`) and `HostGitIndexGuard.swift:180`, and `WorktreeManager.swift` (two); the stop of enclosing projects' chats (H3-D185); the
    carry before the agent's first turn (H3-D176 (4)); the Remotes card's label.
51. (L7-8, X-(g)) A repository with a split index cannot carry changes into a new chat (like every staging step). (L7-9) Acknowledged recovery records are settled again at every launch (no visible effect). (L7-10) A git call
    killed while printing leaves only what it printed before; Nucleic reports the failure and does not use that output. (L7-11) Two measured performance rows of round 6h stay above their target on a loaded Mac.
52. (L7-12, H3-D190) A HEAD reflog without line breaks that is under 16 MiB can still make each `git status` in that worktree take a few seconds; a larger one is refused (M37', which no longer names `git reflog expire`).
53. (L8-5 and review RK-1; **CLOSED by round 6l (H3-D240 and H3-D227); the text below is kept as it was written before the round**) The fold of H3-D214 treats a dotless ı (U+0131) as the letter i, which APFS does not: a carried change that uses both spellings of one name is not applied, and two such
    folders count as one in Nucleic's checks; the review found it lets a user's own folder spelled with ı count as Nucleic Control. **And two Unicode-16 pairs are NOT closed by the code as tested**: U+105C9 with (U+105D2 U+0307) and
    U+105E4 with (U+105DA U+0307) (the kernel's decompositions are newer than Foundation's): `git apply --3way` and `--index` write outside the work tree through them (measured, F4). Takes: round 6l (H3-D227 and the fold). **[Second pass: taken by round 6l; nobody takes it now.]**
54. (L8-1, A6i-1 after H3-D223) If a message reaches a chat that Nucleic restarted in its project in the instant between the chat's creation and the start of the carried prompt, that message may run before the carried prompt, and
    the carried prompt is then not sent; the chat no longer stops accepting messages.
55. (L8-2) On an HFS+ volume, which ignores some invisible characters in names that APFS keeps, Nucleic's check of a carried patch can miss two names that HFS+ treats as one (APFS, the default, is not affected). Also not covered:
    the fold's agreement with APFS is measured only for the tables of facts F3 and F4.
56. (L8-3, K1-5) On a volume without an exclusive rename (exFAT, FAT, and possibly SMB or NFS, not measured), an agent can replace the copied file's name in its own folder in the instant between Nucleic's check and its rename;
    it can only replace an entry it made itself.
57. (L8-4, H3-D217; **the foreground-program part is CLOSED by round 6l (H3-D242), by the group kill, on macOS and, by measurement, on Linux; the rest of this item stands, and the first sentence below is kept as it was written before the round**) When a pre-land hook runs past its time limit, Nucleic stops the hook's shell (first politely, then by force), but a program the hook started in
    the foreground without `exec` can keep running after the landing is rejected. (L7-13) A pre-land hook that starts a background program no longer holds up the landing, but that program keeps running. **Not recorded in any plan:**
    a hook reaped in the instant before `terminationHandler` runs can still be signalled by pid (microseconds; pid reuse), and a cancelled `land` no longer stops the hook early (it waits for the hook's exit or its limit plus two graces).
58. (L8-6, H3-D220) After a fetch that writes a `FETCH_HEAD` file larger than 64 MiB, Nucleic runs no git in that folder, the next fetch included, until the file is deleted (M37' says so): the bound is verb-blind. Takes: a later polish
    round (a verb-aware bound).
59. (L8-7, L7-15, L8-17) A refusal raised before Nucleic knows the repository decides whether to name a git command from the folders agents can change at that moment, which can differ from the ones the call was checked against if a
    project changed in between (fail safe or one sentence too many); a host-run project nested inside a sandboxed project's folder still gets the sandbox route in such texts; if Nucleic cannot tell whether a folder lies inside the
    folders agents can change (a path it cannot resolve), a refusal for that folder keeps the sandbox wording and names the git command for the agent. Takes: a later polish round (L8-7).
60. (L8-8) A file below a folder whose name starts with a dot inside `refs` (such as a Finder folder) still counts towards the size check although git never reads it, so it can refuse git in that repository until it is removed.
61. (L8-12) The warning about a repository's `.mcp.json` that Nucleic did not read comes from a second look at the file, so an agent that changes the file in between can make the warning appear or not appear wrongly.
    Takes: a later polish round.
62. (L8-13, L8-14) Opening a file in the editor reads it on the main thread (a file on a network volume that does not answer can make Nucleic's window wait); the editor and the transfer check refuse a readable file whose path
    Nucleic cannot confirm (a name that is not valid UTF-8 on a volume other than APFS). Takes: a later polish round.
63. (L8-15) Showing a git banner for a folder whose repository Nucleic could not find checks that folder on disk while drawing the banner; on a slow network volume this can briefly hold up Nucleic's window. (L8-16) After you delete a
    project whose chats ran on your Mac without a sandbox, a sandboxed project you then add for the same repository gets texts that say its chats run without a sandbox, until Nucleic is restarted. Takes: a later polish round.
64. (L7-14, H3-D207) A standby placement begun on this Mac before it took a Codex chat over, and finished after the chat left this Mac again, can leave this Mac's standby copy one refresh behind until the next lane change.

*Carried from the 6i plan's section 9 (not renewed by 6j or 6k).*
65. Error banners built from non-git errors (project-key, Hydrangea, persistence: 36 sites of `"…: \(error)"` in `AppStore.swift`) may print Swift dumps; they carry no git command and no agent text. About 0.5 day. Takes: a later polish round (not named in the notes).
66. A rebase onto a target that moved during the rebase leaves an attention record that blocks later ships until acknowledged (Z6h-7); `resyncBranch` advances its record after a failed clean-up (C-1), so the chat's own worktree may stay
    mid-merge with no recovery item; a multi-URL change journaled across a crash completes without M51 (Y-(d)); `isRecordedInTrust` folds every recorded directory on a byte miss (C-5); listing A's cache entries are never evicted;
    a placeholder made in the microsecond before its record is written stays after a crash (6h W1 row 15); a firmlink added by a newer macOS is not in the fixed list (H3-D177), and "a volume mounted twice" is a two-names case the fold does
    not close. Takes: a later polish round (not named in the notes; each of about 0.25 to 0.5 day, as the 6i plan sized them).
67. A convert needs the data root and the control base on one volume (M71); a flooding write runs to its time limit (H3-D178) and a clone outside every root that prints more than the cap is killed, not drained, leaving nothing and no
    M47 (an owner note, 6e: the owner decides whether that is wanted); carried changes that touch a symbolic link are not applied (H3-D176); End Rebase only in a recorded chat worktree (H3-D180); a user who switched a project's sandbox
    off sees no git command in these texts (H3-D175); one click per sandboxed chat per launch before its terminal (H3-D174). These are the round's honest losses.

*Recorded in no plan; found by the closure audit of 6k and by the writers of 6j (list (e)), now recorded.*
68. Writers of 6j: A6i-1's registration window (L8-1 above narrows it); the full case fold (ß/ss, ligatures), closed by H3-D214 in 6k except item 53, and HFS+ ignorables for the carry check (item 55); the owners' union carries its holders (`hostRunHolders`) and has not been
    re-checked in 6k (`HostGitTrust.swift` untouched by it); `routeKey` is called on the main actor from the banner path and may `lstat` or `realpath` (L8-15); K1-5's `fstatat`-then-`renameat` window is stated in H3-D199's text only;
    the "2000" bound of a recovery text (T6i-7) was a tripwire, not structural, and is partly obsolete since H3-D221 (300 for git's words).
69. Round 6k, now recorded: a clone **outside** every root that prints more than the cap is killed, leaves nothing, and shows no M47 (item 67); the route-key sites and the post-clone lock backstop have no failing test (item 50); the
    fold's agreement with APFS is measured only for the tables of F3 and F4 (item 55); a failed move whose copy has a deny ACL or a locked inner item keeps its copy (the kept copy's top is `u+rwx`) (review RK-3).
70. Open against the proof table, not limits of the product: `k-mcp` and `k-mcp-actor` do not bite on macOS (the FIFO read returns at once; the class-T repair, a link at `.mcp.json`, is not yet in the tree); `k-empty` bites only if
    the test process's cwd is a plain folder; `k-flags-mask` bites only when not root; `k-move-unlock` rests on an untested assumption; `k-m8` is dropped; `w5-main` (6h) does not bite on macOS; `h-refresh`'s test traps; `h-walk` bites only
    with `maxHeld = 100`; the `j-hook-*` rows fail under revert only by a 30-second watchdog; `j-erfail-bound`'s second test may no longer fail. Takes: the final integration. **[Second pass: taken by the final proof pass over the 417-row table; its result, with "rows that do not bite", goes to the block at the end of section 9. The final preparation lists as declared pins that may not bite `k-mcp`, `k-mcp-actor`, `k-detect`, `w5-main`, `l-fold-decomp` where Foundation already decomposes the two letters, and `k-flags-mask` as root; `k-m8` is dropped; `j-erfail-bound` was re-targeted at the last arm of `endRebaseFailureText`.]**

*Part K's own stated limits (plan §7.1 and §7.4; the rest of it is in items 38 to 44 above).*
71. Build and Run still execute agent-written code after a click: the confirmation informs, it does not sandbox; target and script names still enter the shell string (H3-D201 and H3-D224 refuse names with a byte outside
    `[A-Za-z0-9._:/+@-]` or starting with `-`, and the dialog shows the command as data); reading any host file through `copy_artifact` when host execution is ON stays, by design, with no card in Auto; a held folder that the agent
    renames after the check still receives the file wherever it now is (always inside the agent's own mounts).
72. Found on the way and not in scope (part K §7.4, each of the same class): the Obsidian bridge installer writes the plugin into `<vault>/.obsidian/plugins` by path (a vault inside an agent folder is served only through the
    bridge, D-K, but the installer is not changed); `SessionController` and `MCPApprovalServer` tell the agent that every `copy_artifact` call asks the user, which is untrue in Auto with host execution on (older); through the
    Control container's sessions mount an agent can plant attachment references into any chat's transcript that a click then opens (S10). Takes: the storage landing and a later polish round.

*Added by the second as-built pass (2026-11-26): the limits of app round 6l and of its correction (items 73 to 82), of package round 10 (items 83 to 107, 110 to 112) and the two the final freeze showed (items 108 and 109).* Each is one sentence and names who takes it; "not named in the notes" means no report names a taker.
73. (RL-2, H3-D227) The scan that finds a patch making a symbolic link (`createsSymbolicLink`) is sound only for the output of the app's own `git diff HEAD --binary`: git's `apply` also takes `new file mode 120000 ` with a trailing space or tab, `0120000` and `+120000`, which `git diff` never writes, so a stored or foreign patch (the kept `.nucleic/carried-changes.patch`, which an agent can write) must never be judged by this check. Takes: whoever changes the app to apply a patch from disk (the doc of the function says so; the review's alternative is to parse the mode as git does).
74. (RL-3, H3-D227; suspected, not measured) On a volume that is neither APFS nor HFS+ (for example an SMB share served with 8.3 short names, where two ASCII names such as `longname` and `LONGNA~1` can be one name) the claim that two all-ASCII names are one name only when equal after ASCII lowering is not proven, so the `nonascii-link` rule does not cover a link made behind such a name. Takes: no taker named (the supervisor ruled it a stated limit in round 6l; the review's smallest fix is to refuse a link-creating carry when the worktree's `f_fstypename` is not `apfs` or `hfs`; the closure audit of round 6k, which lists the later landings, predates it and does not name it; checked at the final record).
75. (the honest loss of H3-D227) A carried patch that creates a symbolic link, or turns an entry into one, while any listed path (also an unrelated one) is not ASCII is not applied and is kept as the patch file with the usual note. Takes: nobody; the owner may switch the rule off in one place.
76. (RK2-4's Linux part, H3-D242) The review of round 6l found the group kill unproven on Linux (a hook that did not lead its own group would be signalled by pid only); the final Linux pass measured that the hook does lead its own group there and that the child half of `aHookWithAForegroundChildIsEndedWithItsWholeGroup` ran and passed, but that is one run of the test and not a run of the revert row `l-hook-group` (a macOS row; whether it was run on Linux is not recorded in the notes), and where `getpgid(pid) != pid` `signalHook` signals the single pid and the test skips the child half. Takes: the Linux round of item 82.
77. (H3-D241) Verbs that read other worktrees' `HEAD` whole and are not in the resolver's list (`log --all`, `rev-list --all`, `fsck`, `repack`, and `for-each-ref` with `%(worktreepath)`) are not bounded by the table, and the app runs none of them with `--all` that was found. Takes: landing 1b.
78. (RK3-2, H3-D218) The post-clone backstop that clears the lock bits of a clone found locked after the check has no test for a system flag (`SF_IMMUTABLE`, `SF_APPEND`, `SF_NOUNLINK`), because setting one needs root, and a clone that carries one stays unremovable in that race; the item was closed without proof. Takes: nobody (it needs root).
79. (RM-5, pre-existing) The banner "Move failed saving the project; the original was left untouched. <error>" (`AppStore.swift` 9447) prints the raw `\(error)`, which for a Swift error is a dump, and is not composed by `moveFailedText`. Takes: a later polish round (the supervisor: "stated, later polish"; that is the only source: the closure audit of round 6k lists the polish round's items as L8-6, L8-7, L8-12, L8-13, L8-15, L8-16 and W6-3, and RM-5 is not among them, so the polish round's list gains it when it is made).
80. (stated limits of round 6k that round 6l left as limits) RK1-2: a routed refusal with no resolved location in a host-run project's own folder shows M96, which tells the user to move the folder back inside the project or add it as a project, although it is inside one (wording; introduced by H3-D216); RK1-5: the dead wording of M8b' (`unsupportedLayout`) is still in `AppStore+HostGit.swift` and is to be deleted; RK2-7: M37' sends the user to the project's `.git` but not to `.git/worktrees/<name>`, where a chat's `sequencer`, `rebase-merge`, `BISECT_START` and `HEAD` and a sibling's `HEAD`, `gitdir` and `locked` live, and "ask the agent to remove it" is wrong advice for a `HEAD` or `gitdir`; RK3-5: a failed move whose copy has a deny ACL on the original's top, or a locked or read-only item inside the copy, keeps its whole copy in the control base (M47 is true) and leaves the kept copy's top `u+rwx`; RK3-6: the mask of settable flags in `ProjectRelocator` (`0xFFFF`) includes `UF_COMPRESSED`, `UF_TRACKED` and `UF_DATAVAULT` (suspected unreachable); RK3-7: limit L8-1 is worded too narrowly (the carried prompt is also lost silently when the engine is switched, and the input that slips in starts the agent before the carried changes are checked and applied); RK3-8: the move banner shows `GitPromotionError`'s own words ("refusing to promote: …") in "Move failed; …", which names an operation the user did not run. Takes: **what the closure audit of round 6k says** (its section 1f, "What the landing hands on"): RK1-5 is the audit's "delete the dead M8 wording (`AppStore+HostGit.swift:1075-1080`)", which it lists among the later landings without naming which one; **for RK1-2, RK2-7, RK3-5, RK3-6 and RK3-8 the audit says nothing and no taker is named**; RK3-7 is limit L8-1, which the audit checks as "true of the code" and puts in neither list. The audit's two lists are: landing 1b (AU-1: L7-2, the carry's walk-to-write race, L7-16, L8-9, L8-10, L8-11) and a polish round (L8-6, L8-7, L8-12, L8-13, L8-15, L8-16, W6-3 if wanted); none of the seven limits of this item is in either. The takers the second pass hoped for ("a later polish round, or landing 1b where the closure audit of round 6k says so") therefore exist for none of the seven in so many words; the polish round, when it is made, takes them from this item.
81. (the proof rows of round 6l and its correction; results: the block at the end of section 9) `l-fold-decomp` bites only where Foundation's decomposition lacks U+105C9 and U+105E4 (measured lacking on the Mac and on Linux; its table-pin twin `l-fold-decomp-table` bites everywhere), `l-hook-group` is a macOS row, RK3-2 has no test, and `l-pin-largepatch`, `l-pin-honest`, `l-pin-seam` and `l2-index-pin` are pins that pass and prove nothing alone. Takes: the final proof pass (the block at the end of section 9).
82. (Linux only, H3-D242; the supervisor's ruling: a stated limit of this landing) On Linux a pre-land hook that exits at once but leaves a background program in its process group is reported as exited only when that program ends (Swift 6.3.3 Foundation: `terminationHandler` fires at 4.00 s for `sleep 4` and not within 15 s for `sleep 31`; a hook that just exits is reported at 0.00 s), so `runPrelandHook` answers "pre-land hook timed out after 10s" and the land is rejected where macOS lands it, and the hook suite's test process crashed in libdispatch in 4 of 10 parallel runs (0 of 6 with `--no-parallel`; not reproduced by the hook's launch recipe in a standalone program); the measured remedy is to take the exit from a `waitpid` on a helper thread (0.00 s) or from polling `waitid(P_PID, pid, WEXITED|WNOHANG|WNOWAIT)` every 10 ms (0.01 s; `WNOWAIT` leaves the zombie to Foundation, so the pid cannot be reused first). Takes: a Linux round (`nucleicd` reaches `runPrelandHook`).
83. (L10-1, H3-D228) A call that is not a read and has a location or an init target (a write, and also `pack-objects --stdout`, `bundle verify` and `ls-remote <remote-name>`, which write nothing) runs past its capture limit to its end or to its time limit (600 s by default), its output past the limit dropped, and then fails with `readOutputTooLarge` after its after-call steps, so a flooding call holds a spawn slot for up to its time limit. Takes: the owner (accepted with Q-A1).
84. (L10-2, H3-D228) A call with neither a location nor an init target (pass-through programs, `clone`, `config --file` forms, `ls-remote <url>`, the probes) is still killed at its capture limit, so a `clone` past it is cut half-made, whereas the app drains `clone`. Takes: package round 11, which decides whether to drain `clone` (no package caller sends it).
85. (L10-3, H3-D229) The table of state files bounded before a call is not a completeness proof: it lists the files measured or named by review (Apple git 2.54.0; Linux git 2.39.5, 2.47.3, 2.56.1), and a file git reads whole that is not listed, a file that grows between the check and git's read, a ref a verb names explicitly, a per-worktree ref (`refs/worktree/…`, `refs/bisect/…`, `refs/rewritten/…`) that a linked worktree's `HEAD` names (RA-7) and `rebase-apply`'s per-commit patch files are bounded only by the call's time limit and output limits. Takes: package round 11 for the per-worktree ref; the owner for the rest.
86. (L10-3b, H3-D229) A sibling worktree's reflogs (its `logs/HEAD` and the reflog of the ref its `HEAD` names) are kind-checked but not size-bounded, and git was not seen to read them for the verbs measured. Takes: the owner (the RR1-2 ruling, a narrowing of Q-A7).
87. (L10-4) The bounds of one-line state files are 8 KiB in the package and 4096 bytes in the app, both above any honest content. Takes: nobody.
88. (L10-5, H3-D232) The firmlink list is macOS 27.2's, so a later macOS that adds a firmlink is not known to the package's bundle test (the app has the same limit, H3-D177), and the rewrite matters only for that test. Takes: nobody.
89. (L10-6, H3-D237) The snapshot's dirty check and the transfer's clean check accept up to 256 MiB of `status --porcelain` output (about 4 million changed paths), beyond which a snapshot or a transfer fails, and no test exercises either site, at real scale or through a DEBUG pin. Takes: package round 11 (the pins).
90. (L10-7, H3-D236) The package's name fold uses Foundation's decomposition and case folding plus two measured kernel-only decompositions, so a newer kernel table is not known to it, and U+0131 is folded as Foundation folds it; the fold only refuses, holds or orders names. Takes: nobody.
91. (L10-8, H3-D238) The static `nucleicd` is proven only by compiling and linking it for aarch64 and x86_64 musl (debug and release) and by the `MuslRuleProbe` executable run natively and under user-mode emulation; no package test runs on musl (Static Linux SDK 0.1.0 has no test framework) and `nucleicd` itself was never executed. Takes: the owner (the CI home is kept manual).
92. (L10-9) `hydrangead`, the Linux workspace daemon, does not compile for musl; only `nucleicd` is static. Takes: the owner (default Q-E2: not now; a design round when a static `hydrangead` is wanted).
93. (L10-10, H3-D238) The musl build script takes the newest SQLite amalgamation listed on sqlite.org at build time, and round 10's proof used 3.54.1 (sha256 `0a9c8e34…`). Takes: the CI port (a later task; no round named).
94. (L10-11, H3-D233) Git before 2.46 ignores `GIT_ADVICE` and keeps printing its hints (the Linux suites ran on git 2.39.5). Takes: nobody.
95. (L10-12, Windows) Nothing of round 10 is compiled or run on Windows; there an admin folder or state file whose attributes cannot be read is skipped as absent (R9-3 is closed on POSIX only), and the bundle test compares a source with the repository's folders byte for byte, so a source inside the repository spelled in another letter case counts as a bundle (`file` allowed, no `--upload-pack` pin). Takes: a Windows round, if one is planned.
96. (L10-13, RR1-4, H3-D229) A `HEAD`, the main worktree's or any admin folder's, that names a ref whose name is not valid UTF-8 refuses every located call `.linkBelowRoot`, reads and writes alike (Linux; APFS refuses such names; the app refuses its own worktree's the same way). Takes: the owner (line (2) of item 107).
97. (L10-14, RR2-1, H3-D228) A program that leaves git's process group while holding git's standard output or error and keeps writing holds a draining `run` or `runRedirected` call, and its spawn slot, for as long as it writes (a holder that only keeps the pipe open already held every call in round 9); the app has the same limit (item 34). Takes: package round 11, with the app's twin in landing 1b.
98. (L10-15, RR2-4, H3-D228) A redirected call refused for its standard error alone leaves its output file holding git's stream (cut on a read, whole on a drain) although the call throws; every package caller drops the file on a throw. Takes: package round 11.
99. (L10-16, RR2-5, H3-D228) A call whose time limit fires after git exited 0 but before its readers reached the end (a straggler of git's group still holding a pipe) is refused (`readOutputTooLarge` when it drained, `timedOut` otherwise) and its after-call steps do not run although git's write completed; the app orders it the same way. Takes: package round 11, with the app's twin.
100. (L10-17, RR2-7, H3-D228) A draining redirected call whose file write fails is built to keep draining, run its after-call steps and return status 128 with an empty file, but no test reaches that branch (there is no write-failure seam). Takes: package round 11 (a DEBUG seam in `copyToEnd`).
101. (L10-18, RR3-4, H3-D234) A destructive replica's reset stops, blocked and with nothing lost, at a "not restored" path that the owner's listing lacks when a folder stands there, until the folder is removed. Takes: package round 11.
102. (L10-19, RR3-5, H3-D235) A parked-edit Discard of a path the lane does not have drops the parked edit and answers `.discarded` even when a link on the path's folders kept it from removing the file, which then stays reachable through that link. Takes: the owner (keep it, or answer `.laneVersionUnavailable`; line (6) of item 107). **The app's flag `nucleic.convergence.implicitLocks` is NOT turned on by landing 1** (the question the second pass left open): package round 10 only removes the reason it had to stay off (HW-S4, the parked-edit Discard by path, now done through the descriptor gate of H3-D235); turning the flag on is a separate decision of the owner, and the limits of items 102 and 103 are among what that decision should weigh.
103. (L10-20, RR3-6, H3-D235) The parked-edit Discard's descriptor gate does not refuse the root replica's reserved names (`.nucleic` at any depth, the lanes-base prefix); the capture is believed never to park such a path, which was not measured. Takes: package round 11 (measure M5, then refuse reserved names).
104. (L10-21, RR3-7, H3-D234; older than round 10) A "not restored" path that a non-destructive replica also holds by digest may lose its hold in a reset whose listing has the same content, the state then claiming the listing's version (suspected by reading, not measured). Takes: package round 11 (measure M6).
105. (L10-22, RA-1 and RA-2, H3-D243) When git cannot list a convergence marker (a damaged object at or below the marker's name, or git broken in the repository), the root follow and the root-lane marker write of that writer refuse with `repositoryStateTooLarge` on every attempt until the ref is removed by hand, so a damaged marker no longer heals itself, and the error type is that case where a `GitError` was thrown before. Takes: the owner (line (3) of item 107); package round 11 if a repair is wanted.
106. (L10-23, tests) The existing test `HydrangeaNodeLanesL1Tests/theRootLanesFilesMoveTheAppliedMarkerAndItCarriesTheFloor` fails in Linux parallel group runs (a race between the test and a detached marker write; it fails with the marker guard removed too: 9 of 10 runs with the guard, 6 of 9 without, 8 of 8 passes alone), and in the Mac whole-package run `HydrangeaServiceTests.anElapsedBudgetRefusalRetriesWithoutARefChange` (a one-second shim budget under load; 3 of 3 alone on the build Mac) and `HydrangeaPersistenceStartupGateTests` (the copy holds no app sources) fail for environmental reasons. Takes: a Linux round for the race; nobody for the two environmental ones.
107. **For the owner's information (not blockers; the closure audit's eight lines; each is a narrowing, a restoration or a consequence of a change the owner approved, and none of them was covered by a question):** (1) a reftable repository is refused as `.reftable` again (the first bounds called its stub `HEAD` a bad ref name; the fix restored round 9's code), and the check now runs before any bound, also for a planted stub `HEAD` or `reftable` entry (no net change from round 9); (2) a `HEAD` (main or any linked worktree's) that names a ref whose name is not valid UTF-8 refuses every located call `.linkBelowRoot`, reads included (Linux only; Q-A7's ref-name rule had no such clause); (3) the follower's marker guard, approved as `cat-file -s` and a 64 KiB size rule, was built as `for-each-ref` with a type rule too, so a marker that is not a commit is refused, a non-zero exit of the listing makes `follow` and `recordLaneApplied` throw `repositoryStateTooLarge` where they threw a `GitError`, and a damaged marker no longer heals itself;
    (4) Q-A7 approved the bounds "in every admin folder", and the two reflog bounds (`logs/HEAD` 16 MiB, the reflog of the ref `HEAD` names 64 MiB) were narrowed to the main git directory and the call's own worktree, so one long-lived lane cannot refuse every call of the repository; (5) Q-A7's table did not list `refs/stash`, and the loose `<C>/refs/stash` is now bounded at 8 KiB as in the app; (6) a parked-edit Discard of a path the lane does not have answers `.discarded` while a link on the path's folders kept it from removing anything (Q-A11 described only the `.laneVersionUnavailable` branches); (7) a draining call killed by its time limit or by a cancel after it passed its limit throws `.readOutputTooLarge` (or `CancellationError`), not `timedOut`, and runs no after-step (Q-A1 said only "drains to its end or its time limit"); (8) a destructive replica's reset can now stop at a stray folder at a "not restored" path that the listing lacks, until the folder goes (a consequence of Q-A8). Takes: the owner (information).
108. (parity differences found; the parity suite does not assert them) On the pinned `ls-remote -b` call the app sets `GIT_ALLOW_PROTOCOL` to the list `https:ssh:http` (no `file`) and the package sets it to an EMPTY value (git then allows no transport at all), which is stricter and was found at the final freeze; a SIBLING worktree's `rebase-merge/orig-head` is bounded by the package in every admin folder but by the app only for the call's own worktree (P4 asserts three other rows: `CHERRY_PICK_HEAD`, a sibling's `rebase-merge/onto` and `<C>/rebase-merge/orig-head`); and the app drains `clone` where the package does not (item 84). Takes: nobody for the first two (stricter or not asserted); package round 11 for the third.
109. (older than these rounds) The test `AppStoreProjectMaterializationTests`, "a transiently refused start is re-attempted by the node and lands" (`aTransientReceiverRefusalIsReAttemptedByTheNodeAndLands`), fails when its suite runs under load (red in the suite runs of integrations 6g and 6h, four expectations at `:1042`, `:1043`, `:1044` and `:1049`) and passes alone (5 of 5 in integration 6g; 4 of 5 in integration 6h, where it failed once alone); no file of these rounds touches it, and the 6h report says the same failure was seen with round 9's package in integrations 6e, 6f and 6g. Takes: not named in the notes (a test-side load race; the supervisor calls it class F, an environmental failure).
110. (APP-SPARSE, owner default Q-E1) The app's staging list lacks `sparse-checkout` (review R9-6 applies to both sides), so the app's runner does not treat it as a staging form. Takes: the app's next round.
111. (handed on by the closure audit of package round 10; none is a limit of the product beyond items 83 to 106) For package round 11: the fixes of RR2-1 and RR2-5 with their app twins, RR2-4, RR3-4, RR3-6 (measure M5 first), RR3-7 (measure M6 first), a write-failure seam and test (item 100), the DEBUG pins of the two 256 MiB sites (item 89), the per-worktree ref bound (RA-7, item 85), RA-3 (make `r10-fd-1` record which branch it took, because on a future git that tolerates the plant it passes without biting), RA-6 (the doc of `ProjectConvergenceFollowerRoundNineTests` line 19 still names `refuseHugeMarker` and `cat-file -s`), RA-5 (grep the saved logs of the Linux class-F test for "root lane marker not written: repositoryStateTooLarge"), and whether to drain `clone`; RA-4 (the guard at `recordApplied` runs after a replay that has already written; the next follow retries the marker) is information and has no fix. Takes: package round 11.
112. (what package round 10 did not prove) Nothing of it ran on Windows; the 256 MiB sites have no test; the reverts ran on ONE git per platform (Linux 2.47.3 for 20 rows, Apple 2.54.0 for 69; only the suites ran on three Linux gits) and 49 of the Mac's 69 reverts were never run on Linux; the whole package ran on the Mac only (Linux: 34 filters, 670 tests per git); measurements M5 and M6 were never run; the Linux suites ran as root except three suites re-run as uid 1500; `nucleicd` was never executed. Takes: package round 11 and a Linux round.

**What I am unsure about:**
- **Which git version Apple ships for macOS 27**, the app's minimum (3.4). The earlier "2.39" has no source for macOS 27; drill O0
  records it. Under the recommended answer to question h it does not change the design; under alternative b (not chosen: owner, 2026-11-16) it decides whether Macs
  are read-only.
- Behaviour of the profile not probed: shallow fetches, git-lfs on writes, submodule operations, Windows (3.12.5); and, new with step
  0b's changes, `core.bare = true` through `S` and the include of `config.worktree-carried` (R4 proves both). **Settled by step 0b**
  (2026-11-16, V on 2.39.5 and 2.56.1): a partial clone's lazy fetch through `S` works; `worktree remove`'s child keeps
  `GIT_COMMON_DIR` (and 2.47.3); `move` needs no fix-up (and 2.47.3); the profile refuses `worktree repair`, 3.12.4.
- That the carried-key list is complete for honest results: a missing key gives a different result, never a program run, and the
  keys whose absence changes what is staged are handled (3.12.2). Step 0b classified every key documented at v2.56.0 (S0-14; the
  keys in neither list are now assigned to carried, never carried or an `irrelevant` group with a reason, H3-D92; the groups are step
  0b's and are not yet shown to be exhaustive or written in the matcher's notation, which the fixture test settles when part R6
  generates the fixture and writes the lists, 3.12.2, H3-D108; step 0b's counts are withdrawn); what stays unsure is that the carried keys'
  effects were measured by kind (19 kinds, three versions) and not key by key, and keys a newer git adds;
  `everyCarriedKeyHasAFixtureOrAReason` and `everyDocumentedKeyIsClassified` keep it honest.
- That no verb the app runs makes git rewrite the main worktree's `HEAD` through `S` other than `branch -m`: **settled by step 0b**
  (S, `refs.c`, `branch.c`, `builtin/branch.c` at v2.39.5 and v2.56.0: only a branch rename writes it; the app runs none); LOG18
  `head=replaced` still counts it in the soak.
- Apple's git for step 0b's five checks (drills O27 to O31): a valueless key, the pathspec commit with and without `--allow-empty`,
  `GIT_NO_LAZY_FETCH`, `worktree remove`'s child, and a sparse linked worktree.
- That descriptor writes behave on the Mac's file systems as on Linux, through virtiofs as the agent sees them (drill O23).
- The inert queries' source (S0-11): **settled by step 0b** (no run-command, hook or index write at v2.39.5 or v2.56.0; no request to
  a promisor on 2.39.5 or 2.56.1).
- Apple's git 2.39: every probe here ran Debian's 2.39.5; Apple's build is expected to behave the same for every pin (drills O1 to
  O4 settle it).
- Whether git's default local clone (`clone --local`, used by "Convert to control") can run any program from the source's config;
  git's documentation says it copies objects and refs without the transport (drill O9).
- git-lfs versions other than 3.3: their handling of unsafe `.lfsconfig` keys (drill O10).
- That a guest's rewrite through virtiofs always moves the host's status-change time, which landing 2's tamper evidence relies on
  (drill O11).
- (Under the profile the read list no longer decides safety, H3-D55; kept for alternative b.) The completeness of the read-verb list of 3.3. `merge-tree` was in it and runs merge drivers (second critic, V), so it left;
  `hash-object` without `-w` stays, and runs clean filters like `status` (chain 2). Part C's behaviour tests run every read verb with
  every hook marker installed (B).
- The cost of `core.fsmonitor=false`, of option R and of part K0 on a large repository (drill O12).
- Every app-runner call into a directory inside an agent-writable root before its project is recorded: step 0 listed them; six
  flows are now covered (3.2), and 17 call sites with a non-literal argv were not classified by step 0's scan (they get the profile
  by default, so the risk is a wrong path answer, not a program run).
- The submodule behaviours of 3.6.1's table on Apple's git 2.39: this revision probed them on 2.47.3 only (drill O4).
- That `/var/db/xcode_select_link` is how `xcode-select` records the selection on every supported macOS (drill O1).
- That git-lfs keeps and finds the objects it pushes under the common directory, so that `S/lfs` linked to `<C>/lfs` is all part R5
  needs (H3-D51; drill O10 with R5).
- Whether other existing tests rely on hooks or local remotes beyond step 0's list; step 0 surveyed them and the seams of 5.3 are
  priced; a test that relies on a repository-local data key not on the carried list, or on a repository-local driver other than the
  two SDK tests of T6, would show up at the first integration run.
