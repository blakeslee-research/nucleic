# Session storage hardening (H1-0, R1 and H2-G0 committed; H2, the rest of H1 and H1b proposed)

Status 2026-11-16: **H1-0, R1 and H2-G0 are COMMITTED** on `nucleic/tidy-coral-lynx-jkxd`, on 2026-11-16, in four commits: `0dbe9eb6d`
(H1-0, the hydrangea half), `d8425c3b9` (H1-0, the app half), `005d82678` (R1) and `48790c6b7` (H2-G0). H1-0 and R1 were built and
tested together on the tree at `005d82678`; H2-G0 was built and tested on its own at `48790c6b7`. Nothing on this branch reaches
`dev` until the owner squashes it; no shipped build contains H1-0, R1 or H2-G0. Section 2 is H1-0 as built and section 2A is R1 as
built; both are written against the tip `005d82678`, and their line numbers are the tip's. H2-G0 as built is in section 3.3.15
(its part list is section 3.5.0); its line numbers are those of `48790c6b7`. The owner's drills for H1-0 and R1 (sections 2.12 and
2A.7) and for H2-G0 (H2-G0-O1, section 3.3.15) have not been run. Section 3 (H2) is a work breakdown ready for a freeze,
PLANNED; the rest of H1 and H1b (section 4) exist as working notes and are revised into this document before they are built.
Sections 3 to 7 were written against `nucleic/tidy-coral-lynx-jkxd` at `4223df6e4` plus the H1-0 files then uncommitted; their line
numbers are that working tree's on 2026-11-15 and 2026-11-16. Line numbers move, so every region below also names its function,
and the function is the authority. Implementers do not build: one builder runs the Mac build and `make test`, the hydrangea
package suites, and the Linux compile in a scratch container. No part needs a container runtime or a VM for its tests; the
owner's drills (sections 2.12, 2A.7 and 3.7.3) are the steps that do.

Updated 2026-11-16: the owner answered H2-Q1, H2-Q5 and H2-Q7 and chose the order of the slices (section 5); the supervisor decided
H2-Q2, H2-Q3, H2-Q4 and H2-Q6 on the recommendation (section 7, H2-D39 to H2-D42; section 6 lists both groups). Landing 1 gains a
part K, the data-root format bump and a one-time scan of the sessions root (sections 3.3.13, 3.3.14 and 3.5.1), and grows from 18.5
to 20.0 engineer-days; step 0's additions then raise it to 20.75, the figure of section 3.10 (landing 2 is 7.0, so H2 is 27.75).
H2-G0, built and committed in `48790c6b7`, is a separate item outside both landings: 1.0 engineer-day, which makes 28.75 with H2.
The relocation bug is its own item, R1, committed in `005d82678` on 2026-11-16 (section 2A); it is not part of H2 (section 3.2.3).
The order of the slices is in section 1. The owner was asked again on 2026-11-16, with H2-G0's corrected facts in front of them,
whether the format bump stays in landing 1, and kept it there (section 5, item 5).

Terms used throughout:
- **Sessions root**, written `<root>`: the one directory that holds every session of every project
  (`ResolvedStorageLocations.sessions`, "Chat Storage", by default `~/Library/Application Support/Nucleic/sessions`).
- **Session directory**: `<root>/<id>` for a session whose id is `<id>`. It holds `transcript.jsonl`, its render side files, and
  today the agent home.
- **Agent home** (or **home**): the directory a containerized agent uses as `HOME` and `CLAUDE_CONFIG_DIR`. Today it is always
  `<root>/<id>/claude-home`, for every backend (Claude, Codex, Grok, the ACP wrappers).
- **Shared container**: the long-lived Nucleic Control container that runs every control session
  (`Project.usesSharedControlContainer`). **Per-session container**: a container for one session of a sandboxed project.
- **Host**: the Mac (or Windows PC) running the app, outside every container.
- **Private work directory**: `<parent of root>/.<root name>.nucleic-work`, where `<root>` is the sessions root's resolved real
  path; a sibling of the sessions root that no container the app starts mounts in the default layout, created by H1-0
  (`SessionStorageWorkDirectory`, section 2.4).

## 1. Purpose and threat model

**Purpose.** The host reads, writes, creates, renames and removes files under session directories on behalf of the app:
transcripts and side files, archives, the agent homes it seeds and scrubs before each turn, logins it pushes and reads back,
transfers it imports. Some of those directories are writable by agents running in containers. This plan makes every such host
operation safe against an agent that plants a symbolic link, swaps a directory for a link or another directory, creates a FIFO,
or pre-creates a name the host will later use. "Safe" means: the host never reads, writes, removes or changes the permissions of a
file outside the directory it meant to act on, never blocks on a special file, and never adopts a directory an agent prepared as if
the host had made it.

**Who the attacker is.**

| Attacker | What it can write today (before H2) | What the host does there today |
|---|---|---|
| An agent in the **shared container** | `ProjectCloner.controlBase` (every control repository and its worktrees) and **the whole sessions root**: `SessionController.containerSpec` mounts the canonical parent of the first session's directory read-write (`SessionController.swift:1688-1690`). So it can write every session's directory of every project, host-run sessions included: transcripts, side files, archives, every agent home, and any new name in `<root>` | appends to transcripts and side files; hydrates and repairs them; archives, restores and prunes session directories; seeds, scrubs and writes login and Git files into every home before each turn; reads Codex and Grok logins back after a turn; reads native transcripts for undo, transfer and standby lanes; deletes session directories |
| An agent in a **per-session container** | its own home `<root>/<id>/claude-home`, the project root and the worktree base (`SessionController.swift:1734-1736`). It cannot rename its home or its session directory, which are the mount's own root and the mount's parent | the same home operations, limited to its own home; archiving, pruning and deletion of its own session directory |

Both attackers run as the host user's uid inside the guest (virtiofs presents the host owner), so file ownership does not tell
the host who made an entry.

**What E1 already closed** (credential vault plan, section 4.1, built in `d74ce3247`): no Claude login is written into or read
back from a home; seeded settings lose credential and endpoint keys; and before each host-side step of turn setup the home's two
names (the session directory and `claude-home`) are re-checked to be real directories of this user with the identities recorded
at the start (`ClaudeSessionHomeScrub.verifiedHome`, `stillVerified`). E1 states its own limit: the re-check is a check, not a
lock; a swap inside a system call's window remains, and the complete fix is descriptor-relative (the rest of H1). E1 is on this
branch only; no shipped build contains it.

**The slices, in the order the owner chose on 2026-11-16** (section 5; the order of 2026-11-15 was H1-0, H2, the rest of H1, H1b):
1. **H1-0, stopgaps.** Transcripts and side files are never opened through a link; the archiver extracts and judges in the
   private work directory; Codex and Grok login pushes and read-backs are guarded.
2. **H3 landing 1.** Host `git` hardening: the app runs `git` on the host in repositories whose git settings an agent in a container
   can write. Its plan is `hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md`; this document does not describe it further.
3. **H2, the layout change** (section 3), landing 1 and then landing 2. The shared container stops mounting the sessions root.
   Control-session homes move into a reserved area inside it, `<root>/.control-homes`, and that area is the shared container's only
   mount from the sessions root. Afterwards no container can write any session directory. Before it, independent of every slice,
   comes the small item **H2-G0** (section 3.3.15, about 1 day), built and committed as `48790c6b7` on 2026-11-16: a build that finds
   a data root stamped by a newer build starts no turn and no container at all.
4. **H3 landing 2, together with the rest of H1** (section 4): every host operation under a session home made descriptor-relative.
5. **H1b** (section 4): the plugin side and a `package` twin of the helper type in the hydrangea package.

**What H2 does not do.** H2 does not make the shared container safe by itself. After H2 an agent there can still read and write
every control session's home (settings, hooks, `CLAUDE.md`, other sessions' native transcripts, the per-run MCP and step-hook
files with their approval-server bearer tokens, the Codex and Grok logins pushed into each home), it still sees other sessions'
process environments through `/proc`, and it keeps `controlBase` read-write. Host `git` runs in those container-writable
repositories with no protection against repository-local configuration such as `core.fsmonitor` or filter drivers; that is
slice H3 (see the order above), which has its own plan; it is out of H2. H2 also gives no protection while an older build of the
app that was already running at H2's first launch keeps running, nor during the turns that a later-launched older build without
H2-G0 still starts (the format bump makes such a build refuse new messages and new chats, but not every turn, section 3.3.13), and
some state that such a build's agents, or any shared-container agent before the update, planted in the sessions root remains after
that build quits (sections 3.3.9 and 3.3.14).

## 2. H1-0, as built

**Status 2026-11-16: COMMITTED, drills not yet run.** Built in two commits on `nucleic/tidy-coral-lynx-jkxd`, both dated
2026-11-16: `0dbe9eb6d` ("H1-0, hydrangea: a transcript is never read, copied or restored through a link"; 18 files, 3,714 lines
added and 90 removed: 13 source files of the `hydrangea` package, one of them new, and 5 new test files) and `d8425c3b9` ("H1-0,
app: side files, the archiver and agent logins refuse planted links"; 20 files, 6,210 lines added and 218 removed: 12 app source
files, two of them new, 4 new test files and 4 edited ones). They were built and tested together with R1 (`005d82678`, section 2A)
on the tree at `005d82678`. No public declaration was added. Nothing on this branch reaches `dev` until the owner squashes it. The
owner's drills (section 2.12) have not been run.

### 2.1 What H1-0 is, and what was true before it

H1-0 is the set of **stopgaps** cut from the larger H1 design on its critic's advice: it closes, at each file's **final name**,
every chain in which an agent in a container could make the host act on a file of the user's **without winning a race**: a
symbolic link, a FIFO or a directory already sitting at the name when the host acts. It does not close races (a name swapped
between two host calls that each use a path) and it does not protect intermediate directories (a session directory, a home, or a
directory inside a home replaced by a link); those are the later slices' work (section 2.13 lists each with the slice that takes
it). Throughout this section, a **no-follow open** is an open with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY` whose result is
accepted only when `fstat` of the descriptor says regular file, `O_NONBLOCK` being cleared once that is known. Such an open refuses a
link (`ELOOP`), never blocks on a FIFO, and refuses a directory or any other special file. An **exclusive create** is an open with
`O_CREAT | O_EXCL | O_NOFOLLOW`, which fails on any existing entry, a dangling link included.

In every build before these commits (the shipped channels, and this branch up to the parent of `0dbe9eb6d`), with no race needed:

| Where | What a planted entry did |
|---|---|
| A chat's `transcript.jsonl` (writable by the shared container) | A link at the name made the host append agent-written JSON lines to the link's target, read it into the interface, cut its tail during tail repair, copy it into a transfer and send it to a paired device; a FIFO hung the writer or the reader |
| The render side files `transcript.render-index.jsonl` and `transcript.render-settled.jsonl` (shared container) | The appender opened by path without `O_NOFOLLOW` and pinned no identity, so a link made the host append records carrying excerpts of agent text to any file of the user's; reads were whole-file and blocked on a FIFO |
| An agent's native transcript in its home (both container kinds) | Read through a link by the snapshotter and the standby lane and shipped to peers; copied through a link by a transfer; a FIFO hung the snapshot or the lane |
| The restore path (`DurableFileReplace`) | The stage was created and reopened by path; the comparison reopened it by name |
| The archiver's scratch (`.<id>.restore`, `.<id>.members`, `.<id>.tar.gz.partial` and others inside the sessions root) | tar extracted into a staging directory named in the root, and member names were checked only after extraction, so a crafted archive, or a staging name swapped for a link, let tar write outside the session; extraction restored file flags, ACLs and extended attributes from the archive |
| `.codex`, `.grok` and `auth.json` in a home (both container kinds) | A link at `.codex` or `.grok` was followed by seeding, by the API-key-mode removal and by the login copy, so the host removed or overwrote the user's own `~/.codex/auth.json` or `~/.grok/auth.json`; a FIFO at `auth.json` hung the read-back |

E1 (`d74ce3247`, credential vault plan section 4.1) had already re-checked the home's two names before each step of turn setup;
H1-0 adds the final-name rules below.

### 2.2 The hydrangea half (`0dbe9eb6d`)

**`TranscriptFileOpen`** (`hydrangea/Sources/HydrangeaCore/Transcript/TranscriptFileOpen.swift`, new, `package` access) is the one
place the package opens a transcript-class file by path. It offers `openExisting(_:_:)` (a no-follow open for read, write or
update), `createTruncated(_:)` and `createExclusive(_:mode:)`, `readContents(of:limit:)` (a bounded whole read that throws
`CocoaError(.fileReadTooLarge)` past the limit), `readWindow(of:at:atMost:)` (a positioned read with `pread`), `mappedContents(of:)`
(maps only on Darwin and only on a local volume that is not removable, that is `MNT_LOCAL` set and `MNT_REMOVABLE` clear; reads
elsewhere), `removeFileOrLinkEntry(_:)` (an `lstat`, then `unlink` of a regular file or a link only, never recursive) and
`syncDirectory(_:)` (opened `O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, so it cannot block). A refusal throws the
`CocoaError` family that `FileHandle` threw for an unopenable file, so every caller's existing "cannot open" handling applies.

Its users:
- **The transcript writer, reader and tail repair** (`TranscriptWriter.swift`, `TranscriptReader.swift`,
  `TranscriptTailRepair.swift`) open through it. The tail repair's quarantine file is created exclusively and its directory sync
  cannot block.
- **The restore path, `DurableFileReplace`** (`HydrangeaCore/DurableFileReplace.swift`). The stage `.<name>.<uuid>.tmp` is created
  exclusively and written only through that handle; the kept mode is set by `fchmod` on it. The comparison with the destination
  reads the stage through its own still-open handle and the destination through one no-follow open. The backup
  `.<name>.pre-restore-<UTC ms>` is a hard link made with `linkat(…, 0)` (flag 0 never follows a link at the destination's name)
  and then checked by `lstat` to carry the inspected descriptor's device and inode; on any mismatch it is unlinked and the bytes are
  copied from the inspected descriptor into an exclusively created backup. Planted stage and backup names are unlinked as entries,
  never removed recursively. What remains is written in the type's comment (`:33-44`) and in section 2.13, point 18.
- **The transfer importer** (`HydrangeaTransfer/SessionTransferImporter.swift`) through **`TransferTranscriptFile`** (`package`, same
  file): `firstLine(of:)` reads only line 0, in 64 KiB chunks, and refuses a first line over `maxHeaderLineBytes` (1 MiB);
  `copy(from:to:)` streams from a no-follow descriptor into a stage renamed over the destination (`DurableFileReplace.replace`, no
  backup), so an entry at the destination is replaced and never written through; a file over `byteLimit` (8 GiB) is refused.
  `TransferTranscriptHeader.rewriteFile(at:)` reads with `readContents` and publishes by rename. The removals by path that ran
  before the copies are gone.
- **The session copy** (`SessionCopy.swift`), its hash (`TransferChannel.swift`) and `streamItem`
  (`SessionTransferCoordinator.swift`): the source side copies and hashes through the helper, so a link or FIFO at the native
  file's name skips that payload.
- **The resuscitator** (`HydrangeaNode/Resuscitation/HydrangeaSessionResuscitator.swift`): the mirror is copied into
  `<root>/<id>/transcript.jsonl` by `TransferTranscriptFile.copy`, with no removal by path before it, and the header rewrite reads
  it back without following a link.
- **The lane tail** (`HydrangeaConvergence/LaneNativeTail.swift`): a no-follow open; a file over `nativeByteLimit` (8 GiB) streams
  nothing. **The lanes' native cut and staging** (`HydrangeaNode/Convergence/HydrangeaNodeLanes.swift`): `nativeCut(for:location:)`
  reads its prefix through a no-follow open; `stageNative` reads the source and the placement with `readContents` and replaces the
  placement through `DurableFileReplace`, so a link or FIFO planted at the placement in the standby's home is replaced, never written
  through. The staged write has no test (section 2.13, point 31).
- **The snapshotter** (`HydrangeaCore/HydrangeaSnapshotter.swift`, `snapshotNativeTranscriptWithActivity`) opens the native transcript
  once, takes its size from that descriptor, and reads only the part not yet shipped, in windows of
  `HydrangeaPayload.maxShardPlaintextBytes` (2 MiB) cut where the payload sharder cuts, so the shards are those the earlier whole-file
  read produced. A file over `nativeTranscriptByteLimit` (8 GiB) is skipped, with one log line per session per process (section
  2.7). An unopenable entry (missing, a link, a FIFO) ships nothing that pass.

### 2.3 The app half: side files and transcript reads (`d8425c3b9`)

**`SessionFileOpen`** (`Sources/NucleicCore/SessionFileOpen.swift`, new, internal) is the app's counterpart: `openExisting(_:_:)`
and `createExclusive(_:mode:)` return descriptors; `inspectRegularFile(_:)` gives identity and size from one `fstat`;
`readRegularFile(_:limit:)` reads at most `limit + 1` bytes and refuses growth past the limit (`EFBIG`); `mapRegularFile(_:limit:)`
checks the limit on the `fstat` size and maps only on a local, non-removable Apple volume (it reads elsewhere); `writeNewFile`
creates an exclusive temporary file with an unpredictable name and renames it over the name; `replaceEntry` is `rename(2)`;
`removeEntry` is `unlink(2)`. `Failure.isRefusal` is true for a link, a directory, a FIFO or other special file, or a file over the
limit.

Its users: the render index and settled history (`TranscriptRenderIndex.swift`: every map, create, append, rebuild and removal);
the cursor sources (`TranscriptCursorSources.swift`); the seam check (`verifySeam`), `hydrate` and `previewEvents`, which read one
range of the canonical transcript through a no-follow descriptor; and the diagnostic report (`SessionDiagnosticReport.swift`),
which records a refused or oversized transcript as an issue instead of reading it. The appenders (`AppendOnlyFile`) are always
**pinned**: the identity (device and inode) of the descriptor that wrote the header, or of the adopted descriptor, is recorded, and
a reopen that finds another identity is refused, so an append never lands in another file. A refused side file is treated as an
unopenable optional acceleration: the reader falls back to the canonical transcript, and the refusal is logged once per file.

### 2.4 The app half: the archiver's work directory and its refusal (`d8425c3b9`)

**`SessionStorageWorkDirectory`** (`Sources/NucleicCore/SessionStorageWorkDirectory.swift`, new) is the archiver's scratch space.

- **Placement.** `<parent>/.<root name>.nucleic-work`, where `<parent>/<root name>` is the sessions root's resolved real path
  (`realpath`), so a root reached through a link at its own name gets its sibling beside the link's target. The pure function
  `placement(resolvedRoot:rootDevice:siblingDevice:)` returns the sibling only when it is, or can be made, a real directory of this
  user (mode 0700, checked by `lstat` and by `fstat` of a no-follow `O_DIRECTORY` descriptor) **on the root's own device**, because
  publication is a `rename` into the root. Otherwise there is no work directory: `Unavailability.otherVolume` (the root is at the top
  of a volume), `.cannotCreate` (the folder that holds the root cannot be written) or `.noUsableName`; a link, a file or another
  owner's entry at the sibling's name refuses too. There is no fallback inside the root (decision H1-0-D2).
- **A lock per operation.** Every operation (one compress, restore, staged read or verification) works in a fresh sub-directory named
  by 128 random bits (`randomName()`), mode 0700, and holds `flock(LOCK_EX)` on an `O_DIRECTORY | O_NOFOLLOW` descriptor of it for
  its whole life. After taking the lock the creator compares the descriptor's device and inode with `lstat` of the name, and retries
  with a new name (at most `creationAttempts`, 8, times) when the lock is busy, the open fails or the identities differ. Callers pair
  `beginOperation(sessionsRoot:)` with a deferred `endOperation(_:)`.
- **The sweep.** The first operation of each process sweeps the work directory once. An entry that is not a directory is unlinked
  without being opened. A directory is removed only when the sweep takes its lock without waiting and the name still refers to the
  directory it locked, checked again just before the `rmdir`; a live operation of any process, this one included, is skipped. A
  populated staged unpack `<op>/unpack/<id>/` whose archive `<root>/<id>.tar.gz` is gone is kept and logged, since it may be the only
  copy. On a volume without `flock`, operations run unlocked and the sweep removes nothing. The work directory itself is never
  removed.
- **Removal relative to a descriptor, with a bound.** `endOperation` and the sweep remove a tree with `openat`, `fstatat`, `unlinkat`
  and `fchmodat`, never following a link, holding one descriptor per level for at most `descriptorDepthLimit` (16) levels. A deeper
  sub-tree is removed by path with the archiver's `deleteTree`, which is safe only because nothing but this user's processes reaches
  the work directory in its one placement.
- **Judged extraction.** `SessionStorageArchiver.extractJudgedArchive(_:into:sessionName:members:extract:)` is the one place an
  archive is extracted. (1) The archive is opened once (`OpenedArchive`: a no-follow open, regular file by `fstat`). (2) tar lists it
  twice from that descriptor on standard input (`-tzf -` and `-tvzf -`, rewound before each run), and
  `judgeListing(_:details:sessionName:)` requires every member to lie under `<id>/`, never absolute, with no empty, `.` or `..`
  component, of kind file, directory, symbolic link or hard link only, nothing beneath a symbolic-link member, no symbolic-link member
  listed twice, no hard link to a symbolic link, and hard-link targets under the same name rules. (3) tar extracts from the same
  descriptor. (4) An archive whose size, inode, mtime or ctime changed while it was read is refused. The judge parses tar's text and
  can be fooled (section 2.13, point 7); what confines the extraction is tar's own refusal of absolute names, `..` and writing through
  links it extracted.
- **tar's arguments on macOS** (`extractionArguments(operand:stagingRoot:members:)`): `-x -p --no-same-owner --no-acls --no-xattrs
  --no-fflags --no-mac-metadata -z -f <operand> -C <staging root> <members>`. `-p` keeps the permission bits (executable bits
  matter); the flags after it switch off what `-p` also restores on bsdtar: ACLs, extended attributes, file flags (`uchg` would make
  the staged tree impossible to remove) and Apple metadata. **The order matters**: bsdtar applies its options in sequence, so a `-p`
  after them would turn them all back on (checked on macOS's bsdtar 3.5.3, libarchive 3.7.4). On Linux and Windows the arguments are
  the old `-xpzf`, since GNU tar restores no extended attributes, ACLs or SELinux contexts unless asked. Archive creation is
  unchanged.
- **Publication by rename.** A staged restore or unpack is published with `rename(2)` from the operation directory to `<root>/<id>`:
  a link or file planted at `<id>` makes it fail (`ENOTDIR`), and a non-empty directory too (`ENOTEMPTY`); the directory is checked
  again under the session's lock just before the rename. The member list and the partial archive live in the operation directory.

**Refusal handling.** Where there is no work directory, every archive operation throws
`SessionStorageArchiver.ArchiveError.workDirectoryUnavailable` before anything is staged, and nothing is created, used or removed
inside the root. Its text, which the user sees, is: "Chat Storage is at the top of a volume, or in a place where Nucleic cannot
create a folder beside it, so archived chats cannot be opened or archived there; moving Chat Storage into a folder on that volume
fixes it". `SessionStorageArchiver.restoreForHydrationReporting(sessionDir:)` returns `HydrationRestore.present`, `.absent` or
`.failed(reason:)`; with archive mutations on, it learns the reason by beginning and ending one operation. `AppStore.prepareSession`
turns `.failed` into a `PreparedSession` with `storageUnavailableReason` set and no events, and
`AppStore.mayInstallController(for:)` then refuses a controller: the row stays, the reason goes to `lastError` for that session (a
banner), the send path has no controller to use, and nothing creates `<root>/<id>/`, which would hide the archive. The maintenance
pass probes each root at most once per pass (`AppStore.sessionsRootCanBeArchived(_:)`, off the main actor) and skips an unusable
root's sessions, and `beginSessionStorageCompression` catches the refusal without a log line. Reconcile
(`SessionStorageArchiver+Transaction.swift`, its rule C) maps the refusal to "no verdict": nothing is recorded and nothing
quarantined, so the session returns to maintenance once the root is usable.

### 2.5 The app half: Codex and Grok logins (`d8425c3b9`)

**`AgentHomeLogin`** (`Sources/NucleicCore/Codex/CodexAuthFile.swift:170-401`) handles `.codex/auth.json` and `.grok/auth.json` under a
session home by `lstat` checks, by path:
- `prepareDirectory`, directly before seeding: a link or any non-directory at `.codex` or `.grok` is unlinked (never followed), so the
  seeding makes a fresh directory.
- `loginDirectoryUsable`, directly before each login step: anything but an absent name or a real directory skips the step for the
  turn.
- `removeLogin` (API-key mode) unlinks `auth.json` itself, and only when it is a regular file or a link.
- `pushCodexLogin` and `pushGrokLogin` (sign-in mode): the home's current login is read by `readLogin` (no-follow, non-blocking, at
  most `readLimit`, 1 MiB) and the new one is written by `SecretFile.write`, which replaces the entry. Grok's
  `GrokAuthFile.writeToSessionHome` (`Grok/GrokAuthFile.swift:116-135`) makes `.grok` with `mkdir` (0700) when it is absent and opens
  the lock file `auth.json.lock` with `AdvisoryFileLock(sessionHomePath:)` (no-follow, regular file only, at most 5 s of waiting).
- `loginReadable`, `adoptCodexLogin` and `adoptGrokLogin`, after a turn: nothing is adopted unless `.codex` or `.grok` is a real
  directory and `auth.json` a regular file, and the read is the bounded no-follow one. The adoption rule itself is unchanged
  (decision H1-0-D6).
- `SessionController.seedAgentHome` judges its destination by `lstat`: a real directory is topped up, an absent name is made with
  `mkdir`, and anything else is left alone.

A swap of `.codex` or `.grok` between a check and its effect is not closed; the code comments now say what it can do (section 2.13,
point 12).

### 2.6 Limits and constants as built

| Constant | Value | Where | What happens past it |
|---|---|---|---|
| `TranscriptRenderIndex.maximumSideFileBytes` | 2 GiB | `TranscriptRenderIndex.swift:1610` | the side file is refused as corrupt and logged once; reads fall back to the canonical transcript |
| `TranscriptRenderIndex.maximumCanonicalTranscriptBytes` | 64 GiB | `TranscriptRenderIndex.swift:1615` | a rebuild refuses to map the transcript (a sanity bound) |
| `SessionDiagnosticReport` transcript `maximumBytes` | 1 GiB | `SessionDiagnosticReport.swift:136` | the report records a "too large" issue instead of the transcript |
| `AgentHomeLogin.readLimit` | 1 MiB | `Codex/CodexAuthFile.swift:214` | the home's login reads as absent |
| `TransferTranscriptFile.maxHeaderLineBytes` | 1 MiB | `hydrangea/Sources/HydrangeaTransfer/SessionTransferImporter.swift:87` | the header line is refused; the read stops at most one 64 KiB chunk past the cap |
| `TransferTranscriptFile.byteLimit` | 8 GiB | `SessionTransferImporter.swift:77` | a read or copy fails with `.fileReadTooLarge`: the transfer or resuscitation fails, or the payload is skipped |
| `TransferTranscriptFile.chunkBytes` | 1 MiB | `SessionTransferImporter.swift:78` | the copy's chunk size |
| `LaneNativeTail.nativeByteLimit` | 8 GiB | `hydrangea/Sources/HydrangeaConvergence/LaneNativeTail.swift:37` | the lane streams nothing; `nativeCut` names no cut; `stageNative` stages nothing |
| `HydrangeaSnapshotter.nativeTranscriptByteLimit` | 8 GiB | `hydrangea/Sources/HydrangeaCore/HydrangeaSnapshotter.swift:2486` | the native snapshot is skipped, one log line per session per process |
| `HydrangeaPayload.maxShardPlaintextBytes`, the snapshot window | 2 MiB | `hydrangea/Sources/HydrangeaCore/HydrangeaPayload.swift:9` | the read unit; memory is about one window plus the list of shards |
| `SessionStorageWorkDirectory.descriptorDepthLimit` | 16 levels | `SessionStorageWorkDirectory.swift:129` | deeper sub-trees are removed by path |
| `SessionStorageWorkDirectory.creationAttempts` | 8 | `SessionStorageWorkDirectory.swift:120` | the operation is refused (`ArchiveError.missingDirectory`) |
| `AdvisoryFileLock` wait for the Grok home lock | 5 s | `Grok/GrokAuthFile.swift:123` | the push goes on without the lock |
| Side-file refusal log memory | 512 keys | `TranscriptRenderIndex.swift:2192-2205` | the set is cleared and refusals are logged again |

### 2.7 Log lines

Every line H1-0 added or changed, quoted from the code (`<…>` marks a value). None carries a token, a login value or a file's
contents. A line marked **planted** means, in production, that something put an entry the app never writes at that name: during a
soak each one is either a container agent planting a link, a FIFO or a directory, or a leftover from an older build, and is worth
reading. Unless another log is named, a line is written with `NSLog`.

| Line | Source | When it fires | Meaning during a soak |
|---|---|---|---|
| `side_file_refused file=<name> session=<id8> op=<read or append> errno=<n>` (os log, subsystem `com.nucleic`, category `transcript-settled`, error) | `TranscriptRenderIndex.swift:2212-2220` | once per file and operation per process, when a side file is a link, a directory, a FIFO or other special file, or over 2 GiB | **planted** (errno 62 is a link on Darwin, 21 a directory, 22 a FIFO or other special file); errno 27 is an oversized file |
| `Agent home <tag>: replaced a link or special entry at <.codex or .grok>` (log sink `NucleicLogSink.claudeAuth`, as the next five) | `Codex/CodexAuthFile.swift:286-287` | turn setup, before seeding, when the agent directory is not a real directory | **planted** |
| `Agent home <tag>: could not replace a link or special entry at <.codex or .grok>` | `Codex/CodexAuthFile.swift:282-283` | the same, when the `unlink` failed | **planted**, and that seeding is skipped |
| `Agent home <tag>: <.codex or .grok> is not a directory; login step skipped` | `Codex/CodexAuthFile.swift:305-306` | before a removal or a push | **planted**, or swapped during the turn |
| `Agent home <tag>: auth.json under <.codex or .grok> is not a file or a link; left in place` | `Codex/CodexAuthFile.swift:328-329` | the API-key-mode removal | **planted** directory or FIFO at `auth.json` |
| `Agent home <tag>: <.codex or .grok> is not a directory; nothing adopted` | `Codex/CodexAuthFile.swift:365-366` | the read-back after a turn | **planted** |
| `Agent home <tag>: auth.json under <.codex or .grok> is not a regular file; nothing adopted` | `Codex/CodexAuthFile.swift:376-377` | the read-back after a turn | **planted**; also seen once for a home whose `auth.json` an older build copied as a dotfiles link |
| `Native transcript snapshot skipped: size <n> bytes exceeds the limit (session <id>)` (os log `transcriptLog`, notice) | `hydrangea/Sources/HydrangeaCore/HydrangeaSnapshotter.swift:2517-2518` | once per session per process, when the native transcript exceeds 8 GiB | a sparse file an agent made, or an honest transcript past 8 GiB (none is known) |
| `Session storage: refused the archive of <id8>: <reason>` | `SessionStorageArchiver.swift:1245-1253` | once per session and reason per process | **planted**, except as noted, for the reasons: "the archive is not a regular file"; "the archive cannot be opened (errno <n>)"; "the archive cannot be inspected (errno <n>)"; "the archive's two listings disagree"; "a hard-link member is not described by the listing"; "the archive holds a member that is not a file, a directory or a link"; "a symbolic-link member is listed more than once"; "a hard link points at a symbolic-link member"; "a member lies beneath a symbolic-link member"; "an archive member has an absolute name"; "an archive member name holds a NUL byte"; "an archive member is outside the session's directory"; "an archive member name has an empty, '.' or '..' component"; "the archive changed while it was read" (also after Spotlight or Time Machine touches a good archive; the next attempt succeeds) |
| `Session storage: there is no usable private work directory beside Chat Storage (<reason>), so archived chats cannot be opened or archived there; moving Chat Storage into a folder on that volume fixes it` | `SessionStorageWorkDirectory.swift:652-659` | once per root and reason per process | the reasons "it is at the top of a volume" and "a folder cannot be created beside it (errno <n>)" are configuration; "a link is at its work directory's name", "something other than a directory is at its work directory's name" and "its work directory is not owned by this user" are **planted** by something that can write the root's parent (no container can in the default layout) |
| `Session storage: the archiver's private work directory is unusable (<reason>); archive operations that need it are refused` | `SessionStorageWorkDirectory.swift:643-649` | once per path and reason per process; reasons include "an operation directory cannot be created" and "the sessions root cannot be inspected (errno <n>)" | a full or failing volume, or a missing root |
| `Session storage: the archiver's work directory is on a volume without file locks; operations run unlocked there and its start-up sweep removes nothing` | `SessionStorageWorkDirectory.swift:451-454` | once per work directory per process | a network volume; leftovers will accumulate |
| `Session storage: kept a staged extraction of <id8> in the private work directory: its archive is gone, so it may be the only copy` | `SessionStorageWorkDirectory.swift:725-728` | the sweep, at each launch while the case lasts | a crash during an unpack whose archive was then removed; recover the copy by hand |
| `Session storage: extracting <id> failed (<error>); the archive is kept` | `SessionStorageArchiver.swift:753`, `:764` | the transactional unpack, mutations on; the line at `:753` is new and fires when no operation can be begun | an extraction failure, or one of the two refusals above |
| `Session storage compression failed for <id>: <error>` | `AppStore.swift`, `beginSessionStorageCompression` | changed: no longer fires for `workDirectoryUnavailable` | a refused root no longer logs one line per session per minute |

### 2.8 What the user can newly see

- **On a root with no usable work directory** (Chat Storage at the top of a volume, or in a folder whose parent cannot be written):
  a chat that exists only as an archive keeps its sidebar row, opens without history and shows the banner text quoted in section 2.4;
  sending to it does nothing. Before H1-0 such a chat was restored normally. Chats that are not archived work as before; archiving is
  simply never attempted there. The same "no controller, and a banner" now also follows a corrupt archive, a missing `tar`, a full
  disk or a failed rename, where earlier builds gave an empty but usable chat; this is intended.
- **A tampered transcript or side file**: a link, a FIFO or a directory at `transcript.jsonl` makes the chat fail to load, as an
  unreadable file did; at a side file, the chat loads from the canonical transcript.
- **A diagnostic report** of a transcript over 1 GiB carries a "too large" issue instead of the transcript.
- **A refused Codex or Grok login step** leaves the turn running with whatever login the home already holds.

### 2.9 Tests and verification

Tests added (Swift Testing; counted as test functions, a parameterised function once):

| Suite (file) | Package and target | Tests |
|---|---|---|
| "Transcript opens — no symbolic link, no blocking" (`TranscriptOpenNoFollowTests.swift`) | hydrangea, `HydrangeaCoreTests` | 37 |
| "Snapshotter native transcript read" (`SnapshotterNativeReadTests.swift`) | hydrangea, `HydrangeaCoreTests` | 6 |
| "Transfer transcript files — no symbolic link, no blocking" (`TransferNoFollowTests.swift`) | hydrangea, `HydrangeaTransferTests` | 25 |
| "Resuscitation transcript" and "Lane native cut" (`Resuscitation/ResuscitatorNoFollowTests.swift`) | hydrangea, `HydrangeaNodeTests` | 9 |
| "Lane native tail — no symbolic link, no blocking" (`LaneNativeTailNoFollowTests.swift`) | hydrangea, `HydrangeaConvergenceTests` | 5 |
| `TranscriptSideFileNoFollowTests` | app, `NucleicCoreTests` | 30 |
| "Session storage archiver — private scratch and pre-extraction judging" (`SessionStorageArchiverScratchTests.swift`) | app, `NucleicCoreTests` | 24 |
| "Agent login files under a session home: links, FIFOs, directories" (`AgentLoginFileLinkTests.swift`) | app, `NucleicCoreTests` | 19 |
| "a root with no usable work directory" and "refusal in the AppStore" (`SessionStorageRefusalTests.swift`) | app, `NucleicCoreTests` | 6 |

That is 82 hydrangea tests and 79 app tests. `SessionControllerTests`, `SessionStorageArchiverTests`, `SessionStorageContainmentTests`
and `SessionStorageTransactionTests` were edited, not extended. The FIFO cases run under a 10 s bound with a release, so a regression
shows as a failure, never as a hung suite.

Verification, from the commit messages (nothing was re-run in writing this section):
- **macOS, `hydrangea` package, on the tree at `005d82678`**: the full run, 29 targets, 6,581 Swift Testing tests and 43 XCTest
  tests; one load-sensitive failure (`reservingLaneProducersHoldASlowLinkUnderItsLimitWithoutAShed`) that passes alone; the new suites
  three more times. Purity 186 hits with 8 unclassified, unchanged; convergence 553 PASS, 0 DRIFT; ABI fixtures 545 of 545; fixtures
  untouched.
- **Linux, `hydrangea` package**: a cold build and an incremental one; all 29 targets, 6,729 Swift Testing tests and 36 XCTest
  tests; failures only under load that passed alone (tests of the known list, plus `theStreamedTailSweepsExactlyWhatTheListingTailSwept`
  and `reservingLaneProducersHoldASlowLinkUnderItsLimitWithoutAShed`, which touch none of these files); the core, transfer and
  resuscitation suites three times; convergence 553 PASS, 0 DRIFT.
- **macOS, app**: the full suite on a quiet machine, 4,988 Swift Testing tests and 136 XCTest tests, with the one known issue and one
  known load-sensitive test (`aLeasedVMsEnvironmentGoesToTheTapNotTheLocalTrace`) that passes alone; the new suites three more times;
  the iOS scheme builds.
- **Linux, app**: the core target compiles, including the Linux-only branches no macOS build compiles (the work directory's lock and
  descriptor walk, the read path of `SessionFileOpen`). The app's test target does not exist on Linux.
- One more test failed during verification and is not caused by this work: `headlessRunnerReloadsVaultAfterRestartAndMaterializes`
  (`HydrangeaMaterializationMacVerticalSliceTests.swift:911`) fails under CPU contention and passes on a quiet machine. Its dispatch
  ranks the hosts once, parks when none qualifies, and nothing wakes it within the test's 20 s; no file these commits change is on
  that path.

### 2.10 Review history

The landing had three adversarial reviews and its fix rounds five more, all read-only.

| Round | Reviewed | Main findings | Outcome |
|---|---|---|---|
| Landing | the hydrangea half | the stage created and opened by path, following links (M1); the comparison reopening the stage by name, which blocks on a FIFO (M2); the canonical transcript still opened by path in transfer and resuscitation (M3); native transcripts read through links by the snapshotter, the lane and the transfer (X1 to X3); unbounded reads; mapping on every volume | fixed in fix round 1, except the restore path's residuals (section 2.13, point 18) |
| Landing | the archiver | **a second app process's start-up sweep deleting the first process's live operations**, a fault of the landing itself; the parent's privacy not enforced; a linked or mount-point root putting the work directory on another volume; the judge's parsing; the archive rewritten between runs; `-p` restoring metadata; no caps; the root-side names left open | the sweep fixed in fix round 1 by a lock per operation; the metadata on macOS; the rest recorded (section 2.13) |
| Landing | side files and logins | no must-fix item; the `.codex`/`.grok` swap and its missing record; the seeding record; mapping on non-local volumes | the records written, mapping restricted, the swap left (H1-0-D5) |
| Fix round 1 | the app | **a fallback work directory inside the root, which this round introduced** to answer the mount-point finding: the shared container can list and write it, so the sweep's path-based steps could be aimed elsewhere; a removal holding one descriptor per level without bound, also introduced | the fallback removed in fix round 2 (a refusal instead, H1-0-D2); the depth bounded at 64 in fix round 2 and at 16 in fix round 3 |
| Fix round 1 | the hydrangea half | **a 1 GiB limit on the snapshotter's native read, which this round introduced**: a larger chat's snapshots would have stopped for good without a word; the lane staging write through Foundation; recursive removals on cleanup paths; 8 GiB being no memory bound | windowed reads in fix round 2; the staging write through `DurableFileReplace`; the removals before copies dropped |
| Fix round 2 | the app, with no work directory inside the root | no must-fix item; a refused restore shown as an empty chat; a log line per session per minute and a quarantine record for a refused root | fixed in fix round 3 (`storageUnavailableReason`, the probe, reconcile's "no verdict") |
| Fix round 2 | the hydrangea half | **no limit at all on the native read, which this round introduced**: a sparse file made the host read holes without end | the 8 GiB guard and a test with a 16 GiB sparse file, added after this review |
| Fix round 3 | the app's refusal handling, and R1 | no must-fix item; notes recorded in section 2.13 | committed |

In short: the cross-process sweep came with the landing and fix round 1 removed it; fix round 1 introduced the fallback work
directory inside the root (removed in fix round 2), the unbounded descriptor depth (bounded in fix rounds 2 and 3) and the 1 GiB
limit (removed in fix round 2); fix round 2 introduced the missing limit (removed by the 8 GiB guard after the last review). Two of
the last changes, the 8 GiB guard and the removal of the resuscitator's remaining removal before its copy, were not reviewed again.
This history is why each later slice gets a review after every fix round, not only after its build.

### 2.11 Supervisor decisions taken during H1-0

Numbered H1-0-D1 onwards, apart from H2's H2-Dn. Each was taken by the supervisor on 2026-11-15 or 2026-11-16, and **each may be
overturned by the owner**.

- **H1-0-D1. Stopgaps at the final name only.** H1-0 closes what needs no race, at each file's final name; races and intermediate
  directories go to H2, the rest of H1 and H1b. Reason: the H1 critic's order (the worst chains first, each landing reviewable alone)
  and E1's record of fix rounds.
- **H1-0-D2. No work directory inside the sessions root, and therefore a refusal on a root at the top of a volume.** Where no sibling
  can be used, every archive operation is refused with an explanation. Reason: inside the root the shared container can list and
  write everything, and the archiver's steps inside an operation directory go by path (tar's `-f`, `-T` and `-C`, the member list,
  the staging, the publication rename); fix round 1's fallback there let the container aim the sweep's removals. A relocated root is
  always `<picked folder>/<name>` with a writable picked folder, so honest use meets the refusal only with a mount at the root itself
  or a parent that cannot be written. Whether H2 lifts the refusal once no container mounts the root is left open.
- **H1-0-D3. A lock per operation, not one per process.** Each operation holds `flock` on its own directory and the sweep skips what
  it cannot lock. Reason: two release channels share one sessions root on a Mac, and a crashed process's locks drop by themselves.
  Volumes without `flock` run unlocked and sweep nothing (section 2.13, point 17).
- **H1-0-D4. Sixteen levels of descriptors, then removal by path.** Reason: an archive can nest hundreds of directories, a GUI
  process's soft limit is 256 descriptors, and several removals can run at once; below the bound only this user's processes reach the
  tree.
- **H1-0-D5. The `.codex`/`.grok` swap race is left to the descriptor-relative slice** (the rest of H1), and its consequence is
  written in `AgentHomeLogin`'s header and at each call site. Reason: the fix needs the home held open and a directory-descriptor form
  of `SecretFile.write`, which is that slice's machinery; the race gives one attempt per turn.
- **H1-0-D6. Adopting a login a container wrote is kept until E2**, by the owner's decision 3 of 2026-11-15 ("Keep adopting, safely
  read", section 5). H1-0 only makes the read refuse links, FIFOs, directories and files over 1 MiB.
- **H1-0-D7. The cheap parts only of several should-fix items.** Taken: the header line capped at 1 MiB; the removals before copies
  dropped; the stage handle and the checked hard-link backup on the restore path; the archive's metadata flags on macOS; mapping
  restricted to local, non-removable volumes; the swap and seeding consequences recorded in comments. Left (section 2.13): streaming
  the header rewrite and the lane staging, digesting `nativeCut` a chunk at a time, a private copy of the archive before it is judged,
  a judge that does not parse tar's text, caps on extraction, an `fchmod` in place of the seeding's `chmod` by path, and the cleanup
  removals of the importer and the resuscitator. Reason: each left item needs a race, is bounded at 8 GiB, or is the later slices'
  machinery.
- **H1-0-D8. The 8 GiB guard.** 8 GiB is the one bound for native transcripts in the snapshotter, the transfer and the lane, so a
  session is never served differently by different modules; the snapshotter logs a skip once per session per process. Reason: no
  honest transcript approaches it, while an unbounded read of a sparse file costs the agent nothing and the host without end.
- **H1-0-D9. A chat whose archive cannot be restored keeps its row, gets no controller and shows the reason.** Reason: an empty but
  usable chat would let something create `<root>/<id>/`, which wins over the archive for every later read.
- **H1-0-D10. The diagnostic report refuses a transcript over 1 GiB** with a recorded issue rather than building a string of more
  than 1 GiB.
- **H1-0-D11. Commit with the open points of section 2.13**, and without a further review of the last two changes (section 2.10).
  Reason: every open point needs a race, an older build or a configuration a later slice changes, or is honest-use polish; the full
  suites passed on macOS and Linux.

### 2.12 The owner's drills (a Mac with control chats and the container service)

The app's lines below appear in Console, filtered on the Nucleic process. Each drill uses a scratch folder made for it (written
`<scratch>`, for example a new folder in the home folder holding one text file `target.txt`) and a chat created for the drill (the
**drill chat**); none touches a real login. Note each scratch file's size and modification time before a drill and compare them
after. Drills O1 to O4 need one build; O5 needs a second build; O6 needs an external drive or a folder that can be made read-only.

- **H1-0-O1, a link at a side file.** In a control chat, ask the agent to replace the drill chat's `transcript.render-index.jsonl`
  (in `<root>/<drill chat id>/`) with a symbolic link to `<scratch>/target.txt`, then stop that agent. Open the drill chat and send
  one message. Expected: `side_file_refused file=transcript.render-index.jsonl session=<id8> op=read errno=62` (or `op=append`); the
  drill chat's history shows; `<scratch>/target.txt` is unchanged.
- **H1-0-O2, a link at a transcript.** As O1, but at the drill chat's `transcript.jsonl`, copied aside first. Expected: the drill chat
  does not open, and the scratch file is unchanged. Put the copy back and relaunch: the chat opens.
- **H1-0-O3, a link at `.codex`** (a Codex chat in a sandboxed project). From inside that chat's container, replace the home's `.codex`
  with a link to `<scratch>`, holding a file `auth.json` whose content is `{}`. Send the next turn. Expected: `Agent home <tag>:
  replaced a link or special entry at .codex`; `<scratch>` and its file are unchanged; the home's `.codex` is a real directory again.
  Repeat with `.grok` in a Grok chat.
- **H1-0-O4, an archived chat restored.** Set the user default `nucleic.sessionStorage.archiveMutations` to true for the channel
  (`defaults write <bundle id> nucleic.sessionStorage.archiveMutations -bool true`), relaunch, and leave an idle drill chat until the
  maintenance pass archives it (`<root>/<id>.tar.gz` appears and `<root>/<id>` goes). Open it. Expected: its history shows; `<root>/<id>`
  exists again; nothing named `.<id>.restore` or `.<id>.unpack` appears in `<root>`; `<parent of root>/.<root name>.nucleic-work`
  holds no leftover once the chat has opened. With the default switched back off, another archived chat still opens (read from a
  staged copy) and its archive stays.
- **H1-0-O5, two release channels at once, archive maintenance on** (a second build). Run two channels on the same Mac, both with
  archive mutations on, and open several archived chats in each, alternately, also while the other is launching. Expected: every chat
  opens complete; no `kept a staged extraction` line; the work directory holds only directories of operations in flight.
- **H1-0-O6, a root with no usable work directory** (an external drive, or a folder that can be made read-only). Move Chat Storage into
  a folder F there and let one chat be archived (as in O4). Quit, remove the empty `F/.Nucleic Chats.nucleic-work`, make F read-only
  (`chmod a-w F`) and relaunch. Expected: one line `Session storage: there is no usable private work directory beside Chat Storage (a
  folder cannot be created beside it (errno 13)), …`; the archived chat keeps its row, opens without history and shows the banner;
  other chats open normally; no further line during ten minutes of maintenance. Restore F's permissions (`chmod u+w F`) and relaunch:
  the archived chat opens. A disk image attached with its mount point at the root itself gives the reason "it is at the top of a
  volume" instead.

### 2.13 Open points after H1-0

Complete as of the tip `005d82678`; numbered, and grouped by the later slice that takes each. **Race** says whether an attacker has
to win a race; **reach** says which container kind can do it (*shared*: the Nucleic Control container, which before H2 mounts the
whole sessions root; *per-session*: a sandboxed project's container, which mounts its own home). App paths are under
`Sources/NucleicCore/`, package paths under `hydrangea/Sources/`.

*H2 (the exposure ends when no container mounts the sessions root or a session directory; entries planted before the update, or by
an older build running at the same time, stay until the rest of H1 handles them; section 4.1):*

1. **A link or a swap at an intermediate directory.** A session directory replaced by a link makes the host create, append to and
   remove the fixed-name transcript, side files, stages and quarantine files in the directory the link names
   (`TranscriptRenderIndex.swift:1469` and every caller of the two helper types). Race: none for a link planted beforehand. Reach:
   shared. Inside homes (`claude-home/projects/<dir>`, a native restore's destination directory) the same holds for both kinds and
   is the rest of H1's and H1b's; there a link at a parent's own final name also makes the restore's directory sync fail with
   `ELOOP`, so the resuscitator discards a native file it had in fact published (denial only).
2. **The archiver's remaining names inside the root**: the legacy transient names (`.<id>.tar.gz.partial`, `.verify`, `.unpack`,
   `.members`, `.read`, `.restore`), which this build never writes but which reconcile, with archive mutations on, still deletes by
   path or quarantines (`SessionStorageArchiver+Transaction.swift:47-62`); `.<id>.retired`, `.<id>.deleting`, the quarantine
   directories, the quarantine index `.quarantine/` and the integrity-scan cache. Race: none to plant (a planted entry is acted on);
   one to redirect a recursion. Reach: shared. Mutations on only, except the index and the cache.
3. **`.slim` staging** (`SessionStorageArchiver.swift:663-669`; `stageExtraction`, `:1004-1014`): the slim rewrite still stages in
   `<root>/.<id>.slim`; a link swapped in for the new directory during the two listings makes tar write the judged tree where it
   points, and the `setAttributes(0o700)` on it follows the link. Race: yes, a wide one. Reach: shared. Mutations on only.
4. **`deleteEntry` follows links** (`SessionStorageArchiver+Transaction.swift:569-590`): a directory swapped for a link between its
   type check and its listing is recursed through, and the permission repair (a `chmod` by path) follows a link at the final
   component. It is used on `.deleting`, the legacy names and quarantine paths. Race: yes. Reach: shared. Mutations on only.
5. **The quarantine move** (`quarantineLocked`, `SessionStorageArchiver+Transaction.swift:599-626`) renames into a predictable
   `.<id>.quarantine-<UTC>` name that can be swapped for a link, which moves the item anywhere on the volume. Race: yes. Reach:
   shared. Mutations on only.
6. **Consuming the archive** after an unpack (`SessionStorageArchiver.swift:786`) is `FileManager.removeItem`, recursive and by path
   when the archive's name holds a directory. Race: yes. Reach: shared. Mutations on only.
7. **The listing judge's weaknesses, and the archive rewritten between runs** (`judgeListing`, `SessionStorageArchiver.swift:1168-1240`;
   `extractJudgedArchive`, `:1113-1160`): an owner or group name in a header can imitate the verbose listing's text, so a hard link's
   target or a size is read wrong; names are compared exactly while APFS folds case and Unicode normalisation; tar's stderr is merged
   into the listing; and the archive's bytes can be rewritten in place between the listing runs and the extraction (the fingerprint is
   checked only after extraction and misses a same-size rewrite within one timestamp tick). tar's own refusals are what hold. Race:
   none for the text, yes for the rewrite. Reach: shared (archives live in the root). After H2 no container can write an archive, but
   archives written before the update remain, so the judge's own weaknesses stay unassigned.
8. **Mapped files on local volumes** (`SessionFileOpen.swift:264-308`; `TranscriptFileOpen.swift:284-310`, used by
   `TranscriptReader.swift:298`): a side file or the canonical transcript, mapped on a local volume and cut short by another process
   during a read, raises `SIGBUS` and kills the app. Race: none beyond cutting it during a read, which can be repeated. Reach: shared.
   Ends for these files with H2. Most USB SSDs are not flagged removable, so an honest unplug during a read can do the same.
9. **Reads driven by the index** (`TranscriptRenderIndex.hydrate` and `previewEvents`, `:1317-1362`): a forged record length makes the
   app allocate up to the transcript's size. Race: none. Reach: shared.
10. **A relocated root inside a mounted tree exposes the work directory** (`SessionStorageWorkDirectory.swift:16-23`): Chat Storage
    moved into the control base, a project root or a worktree base, or a project whose root contains the data root, lets that
    project's container write the root's parent, and every "private" property of section 2.4 fails. Race: none. Reach: whichever
    container mounts that tree. Taken by H2's mount guard (part C).
11. **The read-back recomputes the home's path** (`SessionController.claudeHomePath()`, `SessionController.swift:2075`, used at
    `:2121` and `:2142`) instead of using the home the turn verified. No capability is gained: a container can leave a regular file
    there anyway. Race: yes. Reach: shared. Taken by H2 part B (H2-D18).

*The rest of H1 (every host step under a home, and the archiver's root-side steps, made descriptor-relative):*

12. **The `.codex`/`.grok` swap** (`AgentHomeLogin`, `Codex/CodexAuthFile.swift:294-353`; `GrokAuthFile.writeToSessionHome`,
    `Grok/GrokAuthFile.swift:116-135`): every step resolves the agent directory by path again after its `lstat`, so a directory that
    flips between a real directory and a link makes the host remove a login file in, or install one into, the link's target, which can
    be the user's own `~/.codex` or `~/.grok` (API-key mode: the user's login file removed; sign-in mode: one login written over the
    other). In the shared container a swap of `claude-home` itself does the same, and `prepareDirectory`'s `unlink`, which runs after
    the seeding re-check, can then remove a `~/.codex` or `~/.grok` that is itself a link (as dotfile managers make them). A container
    holding the home's `auth.json.lock` costs each Grok turn setup up to 5 s. Race: yes, one attempt per turn. Reach: both kinds
    (`claude-home` itself: shared only).
13. **Seeding permissions and copy loops** (`SessionController.seedAgentHome`, `SessionController.swift:2162-2203`; `copySeedEntry`,
    `:2208`): after the `mkdir`, `SecretFile.restrictToOwner(path:isDirectory:)` (`:2203`) changes the mode by path, which follows a
    link, so a swap makes the host set a directory of the user's to owner-only; and the copy loop can land the user's `.codex` or `.grok`
    files, the login included in sign-in mode, in a swapped target (it never overwrites). Race: yes. Reach: both kinds.
14. **The directory-walk race when an archive is created** (`archiveMemberList` and `sha256Hex`, `SessionStorageArchiver.swift:552-611`):
    the member walk and tar read the session by path, so a directory swapped for a link between two steps gets a file of the user's
    hashed and archived; and a FIFO, or a link to a device, swapped in before the hash blocks that thread while it holds the session's
    lock. Race: yes. Reach: shared at once; per-session through its own `claude-home`, read back after the next restore. Survives H2
    for homes.
15. **The Codex runtime prune** (`pruneCodexRuntimeLocked`, `SessionStorageArchiver.swift:218`) calls `FileManager.removeItem` on
    agent-writable `claude-home/.codex/*` paths, and runs even with archive mutations off, for unpacked chats. Race: yes (a recursion
    redirected mid-walk). Reach: both kinds.
16. **The Windows branches**: the `#if os(Windows)` branches of `SessionFileOpen.swift:415-468` (whose `removeEntry`, `:462`, is the
    recursive `FileManager.removeItem`), of `TranscriptFileOpen.swift` (whose `removeFileOrLinkEntry`, `:334`, likewise), of
    `DurableFileReplace.swift`, and of `SessionStorageWorkDirectory.swift`, which takes no lock there, so a second process's sweep can
    remove a live operation. They are path-based and compiled by no suite. Reach: a WSL sibling, where the shared container runs on
    Windows. See also H2's open point 13.
17. **Volumes without `flock`** (`SessionStorageWorkDirectory.swift:450-454`): operations run unlocked and the sweep removes nothing,
    so crash leftovers, including full staged copies of homes, pile up; leftovers with `uchg` or `schg` flags from older builds are
    never cleared and are retried silently by every sweep. No attacker. Owner and mode checks on exFAT, msdos and network volumes are
    H2's open point 12.

*H1b (the hydrangea package's twin of the helper type; the transfer importer's and the resuscitator's writes; the standby lane):*

18. **The restore path's remaining swaps** (`DurableFileReplace.swift:33-44`): the rename publishes whatever entry holds the stage's
    name at that moment (`publish`, `:224`); the kept mode comes from an `lstat` of the destination taken before the stage exists,
    setuid and setgid bits included (`ownRegularFileMode`, `:176-185`, masked with `0o7777`; the copy fallback at `:345` likewise);
    and a swap of the destination between that `lstat` and the no-follow open yields no backup, or the container's own file
    (`preserve`, `:267`). `moveOver(from:to:backup:)` opens and renames its source by name. Race: yes. Reach: shared for the canonical
    transcript, both kinds for a native restore. None gives more than writing the destination directly.
19. **Recursive removals on the cleanup paths** of the importer (`SessionTransferImporter.swift:642-648`, marked open in the code) and
    of the resuscitator (`HydrangeaSessionResuscitator.swift:475`, `:526-530`, `:770`): `FileManager.removeItem` of `<root>/<id>` and
    of native destinations in a home, a cleanup an agent can provoke by making the header read fail; a recursion by path can be
    redirected mid-walk. Race: yes, a tight one. Reach: shared for `<root>/<id>`, both kinds for a native destination.
20. **Whole-file reads of up to 8 GiB** in the header rewrite (`TransferTranscriptHeader.rewriteFile`,
    `SessionTransferImporter.swift:46-48`) and in lane staging (`stageNative`, `HydrangeaNodeLanes.swift:9065-9067`: two reads, the
    placement being in the standby's home). A sparse file costs the agent nothing. Race: none for the placement, a narrow one for the
    rewrite. Reach: both kinds on the standby (staging); shared (the rewrite).
21. **`nativeCut`** (`HydrangeaNodeLanes.swift:1756-1774`) reads a prefix of up to 8 GiB into memory to digest it in one piece. Race:
    none. Reach: both kinds.
22. **Hard links within a container's mounts** are not detected (`st_nlink` is not read). A container can link only to files inside
    its own mounts, so it reaches nothing it could not already read or write, and appends are stopped by the pin. Race: none. Reach:
    both kinds. Accepted; recorded for H1b's twin to decide.
32. **A sparse native transcript just under the snapshotter's 8 GiB guard is still a heavy pass**
    (`HydrangeaSnapshotter.snapshotNativeTranscriptWithActivity`, `hydrangea/Sources/HydrangeaCore/HydrangeaSnapshotter.swift`; the
    guard is H1-0's, in `0dbe9eb6d`). Added 2026-11-16 after a review of that commit; numbered 32 so that points 1 to 31 keep the
    numbers other text cites. The guard compares the file's apparent size with 8 GiB, and a sparse file is mostly holes: one of just
    under 8 GiB, which costs the agent nothing to make, makes a pass do about four thousand window reads of 2 MiB, and seal and store
    a shard for each window, on one core for seconds to tens of seconds, then record and announce a manifest of about four thousand
    shards. Memory stays bounded (one window and the shard references). The file's size is the agent's to change, so a size that
    shrinks and grows again at each tick makes the next pass start again from the beginning, and the pass can be repeated every tick.
    While a pass runs, `withProjectActivity` holds off the project's shard-store cleanup (garbage collection and eviction), and
    nothing cancels the pass. Race: none. Reach: both kinds. Taken by H1b. The smallest fixes: compare the allocated size
    (`st_blocks` times 512 from the `fstat` of the open handle) with the apparent size and treat a file that is mostly holes like an
    over-limit one, or give each pass a byte budget and carry the rest to the next tick.

*E2 (the content of Codex and Grok logins):*

23. **Adopting a login a container wrote.** A container that can write its home can leave a valid login for an account of its choosing
    with a far-future refresh stamp; the host adopts it into `~/.codex/auth.json` or `~/.grok/auth.json`, pushes it into every other
    session, and the credential mesh offers it to paired devices. Race: none. Reach: both kinds. Kept by the owner's decision 3
    (H1-0-D6).
24. **The Codex adoption leaves the user's file briefly at mode 0644** (`CodexAuthFile.adoptFromSessionHome`,
    `Codex/CodexAuthFile.swift:101-117`: a `String.write(atomically:)` followed by a `chmod`). No attacker; older than H1-0.

*Unassigned:*

25. **No caps on archive size, member count or run time** (`runTar` and the judge): a gzip bomb or millions of members fills the root's
    volume, and the listing is held in memory twice. Race: none. Reach: shared; H2 removes the reach for new archives.
26. **The stale skip check in `SessionOrphanInventory.swift:276`** still looks for `.<id>.read` and `.<id>.restore` in the root, where
    they no longer are (they live in the work directory), so a staged read in flight no longer blocks an orphan's removal. No
    attacker. H2 landing 2's part I edits this file and is the natural place.
27. **The dashboard's stale-cache repair** (`AppStore.swift:14199`) saves an activity cache with zero messages at the current
    `lastSeq` for a chat whose restore was refused, and the entry then looks fresh after the root is fixed. No attacker. Smallest fix:
    skip the save when `storageUnavailableReason` is set.
28. **A banner replaces another banner**: the refusal's reason goes to `lastError` (`AppStore.swift:5942`) and replaces whatever banner
    is showing, as the missing-plugin path does; and the same text is shown for a link, a file or another owner at the sibling's name,
    whose logged reason is the precise one. No attacker.
29. **`deleteTree` by path stops at the first failing child** (`SessionStorageArchiver+Transaction.swift:578-580`), reached from the
    work directory's removal below 16 levels (`SessionStorageWorkDirectory.swift:592-599`); paths over `PATH_MAX`, names that are not
    UTF-8 and immutable files stop it too. The operation directory leaks, and every launch's sweep retries it harmlessly. No attacker.
30. **The work directory is never removed**: a Chat Storage move leaves `<old parent>/.<root name>.nucleic-work` behind, and test
    suites that put a root directly in the temporary directory leak one empty directory per test. Also, a publication rename replaces
    an empty `<id>/` that another channel made in the window (`renamex_np` with `RENAME_EXCL` would close it). No attacker.
31. **Tests that are missing**: the lane staging write (`stageNative`); a file that grows during a bounded read
    (`SessionFileOpen.readBytes`, `SessionFileOpen.swift:312`; only the `fstat` pre-check is exercised); the install path after a root
    becomes usable (that a controller is installed and turns run); the snapshotter's read not reporting to
    `HydrangeaStreamingInstrumentation.holdPlaintext`; and `SessionStorageRefusalTests.swift:340`, which asserts
    `progress.started <= 1` where `== 0` would catch a regression that starts one compression on an unusable root.

**A review claim shown wrong.** Fix round 2's app review said that, after a refused restore, a message sent to the chat would create
`<root>/<id>/` and hide the archive. It would not: with no transcript file `reconstructController` returns nil
(`AppStore.swift:6274`, `:6319`), so there is no controller and the send path drops the message. The path that could create the
directory was the side-file rebuild over an empty history, which fix round 3's early return in `prepareSession` skips; H1-0-D9 then
made the refusal explicit.

## 2A. R1: chats open again after Chat Storage was moved (as built)

**Status 2026-11-16: COMMITTED, drills not yet run.** Built in `005d82678` ("R1: chats open again after Chat Storage was moved"; 7
files, 1,520 lines added and 1 removed: two new source files, four edited ones and one new test file) on `nucleic/tidy-coral-lynx-jkxd`,
built and tested together with H1-0's two commits (section 2.9 gives the full-suite figures). R1 is not part of H2 (H2-D47). It is not
on `dev` until the owner squashes the branch.

### 2A.1 The bug

Found on 2026-11-16 while designing H2. The relocation feature is in `canary` and `dev` (since `907cb26a7a`, 2026-09-02), not in
`main`. Moving Chat Storage (Settings, Disk Space, "Move…") renames or copies the whole sessions root (`StorageRelocator`) and never
touched the database, where every session row stores an absolute `transcript_path` (`<root>/<id>/transcript.jsonl`, written at
creation). Rows are loaded and saved with that value as it is. So after a move every chat older than the move pointed at a file that
was gone: its sidebar row vanished when clicked, a message sent to it was dropped without a word, and the integrity scan quarantined
it under the **old** root, re-creating that folder with only `.quarantine/` in it, which then made "Move Back" fail because the
destination was occupied. Nothing was deleted. A backup restored onto another user name had the same effect.

### 2A.2 The rule as built

`AppStore.repairRelocatedSessionTranscriptPaths()` (`Sources/NucleicCore/AppStore+SessionPathRepair.swift`) runs at the start of
`loadSessions(deferringStartupMaintenance:)`, before any session row is read (`AppStore.swift:4929`): at every launch, and again at
every mid-run `loadSessions` call. It does nothing in a read-only data root. It is idempotent: a repaired row lies under the
registered root and is no longer a candidate.

**The candidate query** (`GRDBMetadataStore.loadSessionTranscriptPathRepairCandidates(outside:)`) reads four columns of the table
`session` and decodes nothing else:

```sql
SELECT id, backend, transcript_path, native_transcript_path FROM session
WHERE transcript_path != '' AND moved_to_device_id IS NULL
AND NOT (transcript_path > ? AND transcript_path < ?)
AND NOT (transcript_path > ? AND transcript_path < ?)
```

The four bounds are `P + "/"` and `P + "0"` for the registered root's lexical spelling `P`, then the same for its Darwin `/private`
twin (the first pair repeated when there is none). Under the column's binary collation `P/ < path < P0` is exactly "starts with
`P/`", because `0` is the byte after `/`; unlike `LIKE`, it respects case. Rows naming a backend this build does not know are dropped,
as the session loaders drop them. On an ordinary launch the query returns no row and nothing else happens: no file check and no log
line.

**The planner** (`SessionTranscriptPathRepair`, `Sources/NucleicCore/Storage/SessionTranscriptPathRepair.swift`) is pure: it is given
the rows, the registered root and an existence probe (`entryExists(atPath:)`, which does not follow a final link, so a dangling link
counts as present). For each row, in this order:

| Condition | Result (`Skip` reason) |
|---|---|
| a tombstone (moved to another device) | left alone, `tombstone` |
| an empty `transcript_path` | left alone, `placeholder` |
| not of the shape `<root>/<session id>/<file name>` with plain components | left alone, `unrecognisedLayout` |
| the stored root equals the registered root (trailing slashes ignored, `/private/{var,tmp,etc}` folded onto `/{var,tmp,etc}`) | left alone, `underCurrentRoot` |
| the stored root differs from it only in case | left alone, `caseVariantOfCurrentRoot` |
| the registered root itself is absent | left alone, `noStorage`; the pass reports that the registered root is absent |
| the stored transcript file, or the stored archive `<stored root>/<id>.tar.gz`, exists (a bare `<id>` directory does not count) | left alone, `storedStorageExists` |
| the stored root does not exist, and its nearest existing ancestor is a mount collection (`/`, `/Volumes`, `/mnt`, `/media`, `/media/*`, `/run/media`, `/run/media/*`): its volume is not mounted | left alone, `storedVolumeAbsent` |
| neither the directory `<registered root>/<id>` **and** the file `<registered root>/<id>/<file name>` exist, nor the archive `<registered root>/<id>.tar.gz` | left alone, `noStorage` |
| otherwise | **rebased** onto `<registered root>/<id>/<same file name>`, the string form session creation writes |

The native transcript path is rebased by root prefix, the remainder below the old root kept (so a home at `<root>/<id>/claude-home`
and one at `<root>/.control-homes/<id>` both work), but only when the stored native file does not exist and the rebased one does;
otherwise it is kept as stored.

**The write** (`GRDBMetadataStore.rebaseSessionTranscriptPaths(_:)`) is one transaction of compare-and-sets on both path columns:

```sql
UPDATE session
SET transcript_path = ?, native_transcript_path = ?
WHERE id = ? AND transcript_path = ? AND native_transcript_path IS ?
```

`IS` compares a NULL native path too. A row saved by anyone since it was planned is left alone, and `updated_at` is untouched. The
write returns the number of rows it changed.

**The journal.** Before the write, every planned rebase is appended to `<data root>/session-path-repair.jsonl` (the data root, which no
container mounts), created at mode 0600, and synced; if the journal cannot be written, nothing is rebased. Each line is one JSON
object with sorted keys and an ISO 8601 date, of the form
`{"at":"<date>","newNativeTranscriptPath":<path or null>,"newTranscriptPath":"<new root>/<id>/transcript.jsonl","oldNativeTranscriptPath":<path or null>,"oldTranscriptPath":"<old root>/<id>/transcript.jsonl","sessionID":"<id>"}`.
A torn last line from an earlier pass is closed first. The journal holds only ids, paths and the date.

**The deadline.** The planner runs on a global dispatch queue, raced in a one-shot rendezvous against
`sessionPathRepairPlanningDeadline` (2 seconds); the first to finish wins. On a timeout launch goes on without a repair, nothing is
written, and the next launch tries again; a plan that arrives late is dropped unapplied.

**The integrity scan** (`AppStore+SessionStorageIntegrity.swift`) no longer re-creates a sessions root that is missing: no quarantine
record, cache or directory is written under it (`SessionStorageIntegrityScanner.rootExists(_:)`; the index's directory is created
without intermediates), its chats are counted as `rootMissing`, and the summary line reports them.

### 2A.3 Log lines

Written through `os.Logger` (subsystem `com.nucleic`, category `session-storage`, notice; `NSLog` where `os` is absent), only when
something lay outside the registered root that is worth a line, and as counts only, never a chat's id or path:

| Line | When |
|---|---|
| `Session storage path repair: <r> of <p> planned chat(s) rebased onto the registered root (<n> native transcript path(s))`, followed by `; the registered root is absent` and `; left alone: <count> <reason>, …` when they apply | a pass that planned or left alone anything |
| `Session storage path repair: skipped, the file checks for <n> chat(s) outside the registered root did not finish within the deadline; nothing written, the next launch tries again` | the 2 s deadline passed |
| `Session storage path repair: skipped (<failure>)` | the candidate query failed (`could not load sessions: <error type>`) |
| `Session storage path repair: skipped, <p> planned rebase(s) not written (<failure>)` | the journal (`could not write the repair journal: <error type>`) or the database write (`could not write: <error type>`) failed |
| `Session storage integrity scan: <n> chats checked, <q> quarantined (<new> new), <m> under a missing root, <l> archive listings read, <c> cached, <r> reconciled` | changed: the "under a missing root" count is new |

During a soak, `left alone: <n> storedVolumeAbsent` means chats waiting for a drive, and a rebased count above 0 at a launch with no
move means rows were written back from an in-memory copy (R1-L6).

### 2A.4 Tests

`SessionTranscriptPathRepairTests` (`Tests/NucleicCoreTests/SessionTranscriptPathRepairTests.swift`), 26 tests: the core rebase,
with no other column changed; an archive at the registered root counting as the session's storage; the native path rebased for a
home in the session directory and for one under `.control-homes`, and kept when its file is not at the new root; every reason a row is
left alone; rows under the registered root costing no file access; the compare-and-set leaving a row changed since planning alone; a
second run changing nothing; a chat moved with the real `StorageRelocator` whose events load again after the repair; the integrity
scan creating no directory under a missing root; a stored root on an absent volume left alone, and one under an ordinary existing
directory rebased; rows from two earlier roots rebased onto a third and back after "Move Back"; the real probe counting a dangling link
as present; case and Unicode-normalisation variants only ever skipped; the candidate query returning exactly the rows outside the
root; an ordinary launch making no file check and logging nothing; the journal line written before the row changes, and a journal that
cannot be written preventing the rebase; a file check that never returns abandoned at the deadline; `loadSessionsRepairsAStrandedRow`,
which fails if the call in `loadSessions` is removed; and the repair skipped in a read-only data root.

### 2A.5 Known limits

- **R1-L1. A drive removed for good.** Someone who moved Chat Storage off drive E (or did so before R1) and then got rid of E keeps rows
  that are `storedVolumeAbsent` at every launch; those chats open with no history, and only a count in the log says why. The only way
  out today is reconnecting E. The follow-up is R1-F1.
- **R1-L2. An empty mount-point directory.** A mount point that stays behind as an empty directory is an existing ancestor that is not a
  mount collection, so the volume is not recognised as absent, and the row can be rebased onto a stale copy at the registered root.
- **R1-L3. A file check that never returns pins a thread.** On a hung network mount the planner's thread stays blocked until the file
  system answers, one thread per `loadSessions` call (mid-run calls on project-move paths can add more while the mount stays hung);
  cancelling the caller does not shorten the wait. A cold, slow disk with thousands of stranded rows can miss the 2 s deadline at
  every launch, and nothing but the timeout line reports it.
- **R1-L4. Journal lines for failed writes.** The journal is written before the compare-and-set, so a failed or partly applied write
  leaves lines that read as applied, and a row that keeps reverting (R1-L6) gets a new line at every launch. Smallest fix: an
  `"applied": false` field, or the planned and rebased counts written beside the lines.
- **R1-L5. Other stale-copy gaps.** Each of these can rebase a row onto a stale copy, recoverable from the journal: another disk with the
  same name mounted at `/Volumes/<name>`; a stored root reached through a link (the relocator standardises paths and does not resolve
  links); autofs `/net` and `/Network`; a lowercase `/volumes` on a case-insensitive disk.
- **R1-L6. A write-back from memory.** A save from an in-memory copy that lands after the repair (a live controller during a mid-run
  project move) can write the old path back; the next launch repairs it again.
- **R1-L7. Smaller points.** The native rebase keeps any remainder under the old root, even one naming another session's directory (no
  worse than before the move). A leftover old root that holds only `.quarantine/` from earlier builds keeps "Move Back" refused until the
  user removes it. The journal's open follows a link at its own name (the data root is not agent-writable, like the database beside
  it). Rows of an unknown backend wait for a build that knows it. A shared-container agent can attach a transcript it planted to a row
  outside the root whose storage is gone (it can already forge any live chat's content); the volume rule stops this for an unplugged
  drive.

**R1-F1, the follow-up.** A storage-settings action, "N chats point at a drive that is not connected: repoint them to the current Chat
Storage", which runs the same planner without the volume rule and writes the same journal. Not built, and in no slice's estimate.

### 2A.6 Review history

The first review found two must-fix items: a row rebased onto a stale copy while its real storage was on an unmounted volume, with the
old path lost (fixed by the volume rule and the journal); and a second full load of all rows, plus file checks, on every launch, which
a hung network mount could stall (fixed by the candidate query and the deadline). Its should-fix items were a bare directory blocking
the repair for good (it no longer counts), chats under a missing root reported to no one (the integrity scan's count, the left-alone
counts), no test of the wiring, and missing tests (all added). It also found three errors in this document's earlier description of
R1, corrected in section 3.2.3. The second review, together with H1-0's fix round 3, found no must-fix item; its should-fix item is
R1-L1 and its notes are R1-L3 to R1-L7.

### 2A.7 The owner's drills

- **R1-O1, Chat Storage moved and an older chat opened.** Note two older chats. Move Chat Storage (Settings, Disk Space, "Move…") to a
  folder on the same volume; the app relaunches. Expected: one line `Session storage path repair: <n> of <n> planned chats rebased onto
  the registered root (…)`; `<data root>/session-path-repair.jsonl` gains `<n>` lines naming the old and new paths; both chats open with
  their history and take a message; the old root's folder is not re-created. Then "Move Back": it succeeds, and after its relaunch the
  chats created in between are rebased the same way. Repeat onto an external drive, which copies instead of renaming (**needs an
  external drive**).
- **R1-O2, a drive unplugged before launch** (**needs an external drive**). With Chat Storage on the drive and some chats in it, quit,
  unplug the drive and launch. Expected: whatever the storage launch gate shows (R1 does not change it); no rebased line and no new
  journal line; no folder appears under `/Volumes`. Plug the drive in and relaunch: every chat opens.
- **R1-O3, the integrity scan after a move.** After R1-O1, find the integrity scan's summary line in Console: it reads `0 under a
  missing root`, and no `.quarantine` folder exists at the old root's place.

## 3. H2 work breakdown (2026-11-15)

Status: PLANNED, written 2026-11-15 from a draft breakdown, a critic's report on it, and a fact-finding pass; the supervisor
accepted all seven of the critic's must-change items and its should-change list (section 7 records how). A second critic then
reviewed this breakdown; the supervisor accepted its four must-change and eight should-change items, applied here (H2-D30 to
H2-D38). On 2026-11-16 the owner's answers (section 5) and the supervisor's decisions on the questions not put to the owner
(H2-D39 to H2-D42) were applied, part K was added (H2-D43 to H2-D46), and the relocation bug was split off as item R1 (H2-D47).
Later on 2026-11-16 step 0, the read-only fact-finding pass, was carried out against the tip `f21ac7ec7`. It confirmed most of this
breakdown and contradicted it in six places: the format bump does not stop every turn of an older build; the agents' versions in the
image are not pinned; the mount guard does not see every mount; the guard's path comparison was specified wrongly; the work
directory's start-up sweep is already descriptor-relative; and five existing tests depend on a rule part B changes. It also found
about ten sites missing from the inventory. The supervisor accepted its findings; they are applied here (H2-D48 to H2-D55), and a
small item before H2, **H2-G0** (section 3.3.15), was added (built, `48790c6b7`, 2026-11-16). H2 itself is not frozen, not built.

### 3.1 What H2 delivers, and what it does not

After H2's first landing, on a Mac, a person can check each of these:
1. From a control chat, `echo $HOME` prints `<root>/.control-homes/<id>`; `ls -a "<root>"` succeeds but shows only
   `.control-homes` (the guest creates the mount point's parent directories, so `<root>` exists inside the container as an
   otherwise empty directory); and `ls "<root>/<another chat id>"` fails with "No such file or directory". The other sessions'
   directories are absent from the container.
2. An existing control chat keeps its agent memory: its first turn after the update moves its home into the shared area once
   (one log line), and Claude's `--resume` and Codex's `thread/resume` continue the same native session (Codex established from
   its source for version 0.167.0, the one in today's image; a later version and Grok are checked by drill, section 3.3.11).
3. A per-session container is unchanged: it still mounts only its own home, the project root and the worktree base.
4. A directory an agent created at `<root>/.control-homes/<id>` before the update, or for a session not yet moved, is never
   used as that session's home, even with a forged home record (`.home-zone`) planted beside it in the session directory: the
   record fails its signature check and is removed, and the directory is set aside inside the shared area and logged.
5. A turn whose session container (shared or per-session), or whose session VM, would mount or share a folder that holds Nucleic's
   own data (any of the five storage locations, the data root, the private work directory) or the Mac's own `~/.claude`,
   `~/.codex`, `~/.grok` or `~/.ssh`, is refused with a message that names no path. The guard sits where the session container's
   spec is built; scratch containers are covered through H3 landing 1's part G, and leased workspaces, the runner daemon and the VM
   engine's own provisioning shares are outside it (section 3.3.7, "What the guard sees").
6. Deleting a control chat removes its home in the shared area without following any link inside it.
7. A native transcript path reported from inside a container (Codex's `thread.path`, the Claude hook's `transcript_path`) is used
   by the host only when it lies lexically inside that session's own home; an absolute path outside the home is never used. For
   the Codex lane the app also refuses a stored path that reaches its file through a link inside the home. A link swapped in
   after that check, and links inside the home on the Claude hook's path, are not stopped by H2 (section 3.3.8).
8. After the first H2 launch on a Mac, an older channel launched on that Mac that has the read-only guard (2026-10-26 on) opens
   read-only: it lists the chats, refuses new messages and new chats, and shows "This data was last written by a newer Nucleic
   (<build>); this build will not modify it." If it also carries H2-G0 it starts no turn and no container at all. If it does not,
   it can still start turns along paths that do not check the verdict (an interrupted Orchestra run at launch, Monitor and Obsidian
   events, messages from other devices, some user actions), and such a turn of a control chat runs in its shared container with the
   whole sessions root mounted. A build that was already running at that first H2 launch is not stopped (section 3.3.13).
9. At the first H2 launch on a data root, an entry of the sessions root that is named like a session id and is a link or not a
   directory is renamed to a dot-name in the root, without following it, with one log line; the data root then holds
   `sessions-link-scan-v1.json` and the scan never runs again (section 3.3.14).

The second landing adds housekeeping: the idle prune of Codex runtime directories in shared homes, archive rules for set-aside
copies, a report of shared-area entries with no chat, and a settings action that prepares control chats for an older build.

**H2 does not deliver:**

| Item | Where it goes | What stays meanwhile |
|---|---|---|
| Host operations inside a home (seeding, scrub, SSH and Git files, login push and read-back, native transcript reads) made descriptor-relative | the rest of H1 | E1's re-checks and H1-0's guards; after H2 the attacker set for a control home is control siblings only |
| The plugin's MCP and step-hook token files, plugin reads of native transcripts, the transfer importer's writes, the standby lane's read of a native file | H1b | as today; J1 and J2 of the H1 inventory (cross-session approval tokens) remain inside the shared container |
| Removal of a session directory (`deleteSession`, `deleteProject`) without following links | the rest of H1 | path removal; after H2 only a per-session container's own home inside it is container-writable |
| Content forgery of Codex and Grok logins read back from a home | vault E2 | owner decision "Keep adopting, safely read" (section 5) |
| Host `git` in container-writable repositories | H3, landing 1 before H2 (its own plan, section 1) | unchanged until H3 lands |
| Rewriting the `session` table's `transcript_path` when Chat Storage is moved | item R1, committed in `005d82678` on 2026-11-16, before H2 (sections 2A and 3.2.3, H2-D47) | rows R1 leaves alone are handled by section 3.3.6 |
| Protection while an older build runs on the same Mac | part K's format bump (section 3.3.13) makes older builds launched after the first H2 launch read-only; H2-G0 (section 3.3.15, before H2) makes a read-only build start no turn at all | a build already running at that first launch re-exposes the whole root until it quits; a build older than the guard (before 2026-10-26) does not read the marker; a guard-aware build without H2-G0 still runs turns on the paths listed in section 3.3.13 |
| Mounts chosen outside the session container's spec: leased workspaces, the runner daemon `hydrangead`, the VM engine's provisioning shares | not planned | none takes a source from a project or a session; section 3.3.7 |
| Clean-up of state planted before the update (or by a concurrent older build): hooks, `settings.json` entries and `CLAUDE.md` in per-session homes; a session directory replaced by a link after part K's scan ran | links before the scan: part K's one-time scan (section 3.3.14). Hooks and `CLAUDE.md` in homes: no slice (the owner chose the scan without option (c) of H2-Q7) | the hooks remain after the update (section 3.3.9); a link planted after the scan remains until removed by hand |
| Links inside a home on the reported-path reads (check-to-read window for the Codex lane; any link on the Claude hook's path) | H1b, the rest of H1 | lexical containment only (section 3.3.8) |
| Removal and set-aside on Windows that a racing WSL sibling cannot redirect | the rest of H1 | path-based Foundation calls (section 3.3.9) |
| Compression of homes in the shared area | not planned | they are never compressed; their storage grows until removed |

### 3.2 Inventory against the code

#### 3.2.1 What each kind of container mounts

| Kind | Built at | Mounts today (host path = guest path) | After H2 |
|---|---|---|---|
| Shared | `SessionController.containerSpec`, `if shared` branch (lines at `f21ac7ec7`) | `controlBase` read-write (`:1702`); **the canonical parent of the current session's directory** read-write (`:1701-1703`); the worktree base when outside `controlBase` (`:1707-1710`); the host's `~/.claude/plugins` read-only when it exists (`:1723-1725`) | the sessions-root mount is replaced by the shared area `<registered root>/.control-homes`; the rest unchanged |
| Per-session | same function, `else` branch (`:1747-1752`) | project root, worktree base, `<root>/<id>/claude-home`, plugins read-only when used | unchanged; the home path comes from the layout type |
| Prewarm | `preparedPrewarmRunSpec` → `preparedContainerSpec` → `containerSpec` | as its kind | as its kind |
| `linux_container` scratch | `NucleicPlatformTools.handleLinuxContainerCall`, `NucleicPlatformTools.swift:2578-2582` | the calling session's worktree, and the repository's common `.git` that `GitDirResolver.commonDirMount` reads from an agent-writable `.git` file (H3's F2), read-write; no session directory | H3 landing 1's part G (before H2) takes the mounts only from the parent spec's own mount roots; H2's guard checks that parent spec (section 3.3.7) |
| Session VMs (Mac and Linux VM tools) | `NucleicPlatformTools.vmMounts(worktree:)`, `:1668-1671` | the worktree, the canonical project root and worktree base (`SessionController.vmShareRoots`) | unchanged; part B adds the share roots to the guard's check (section 3.3.7) |
| Leased workspaces, `hydrangead`, the VM engine's provisioning shares | `WorkspaceLeaseServer.swift:182-199`, `HydrangeadSessionPlacement.swift:110-113`, `VZWorkspaceEngine+Provision.swift` | a lease's checkout tree; a runner host's worktree and credential home; engine-internal shares. No session directory | unchanged; outside the guard (section 3.3.7) |
| Linux `nucleicd` | no container engine (`ContainerServiceSettings.serviceEnabled` is false on Linux, `Project.swift:512-518`) | none | none; H2's code runs only in tests there |
| Windows `nucleic-hostd` | the same `containerSpec`, run by `WslcContainerEngine` | as macOS, on that channel's own data root | as macOS |

The engine applies mounts only when it creates a container (`ContainerizationWorkspaceEngine.performStart`); a live container is
returned unchanged whatever the new spec says, and nothing compares a running container's mounts with the wanted spec
(`ContainerWorkspaceManager.ensureRunning`, `ContainerWorkspaceManager.swift:375-414`).

The only thing a shared-container agent needs from the sessions root is its own session's home at its current path. Nothing else
under `<root>` is addressed from inside: the control and proxy sockets are relayed from the data root's `run/` directory, MCP and
step-hook files are written into the home each spawn, worktrees live under `controlBase` or a separately mounted base.

**Rule kept by H2: a home has the same path on the host and in the guest.** The plugin's MCP and step-hook files are written on
the host at `CLAUDE_CONFIG_DIR` and named to the guest by the same string; undo reads `<CLAUDE_CONFIG_DIR>/<relative path>` on the
host; Codex reports its rollout by an absolute guest path. Only the host path of a control home changes, and the guest sees it at
that same new path. No plugin or `ContainerSpec` change is needed for that.

#### 3.2.2 Who derives or uses the home's location today

Lines are those of the tip `f21ac7ec7`, as step 0 re-read them on 2026-11-16; every entry exists and does what the table says. The
parts' tables (section 3.5) still give the lines of 2026-11-15 beside their functions; the function is the authority.

| Site | What it does | H2 |
|---|---|---|
| `ClaudeSessionHomeScrub.homePath(transcriptPath:)` (`ClaudeSessionHomeScrub.swift:129-133`) | canonical root + `<id>` + `claude-home` | kept as the session-directory rule behind the transcript form of `verifiedHome`; no production caller after part B |
| `ClaudeSessionHomeScrub.verifiedHome(transcriptPath:sessionTag:log:)` (doc from `:182`, declaration `:212-214`) | E1's check of the two names; creates them | gains a location form (part B); the transcript form delegates to it |
| `SessionController.containerSpec` (`SessionController.swift:1439`), home block (`:1454-1498`), shared mount (`:1701-1703`), per-session mount (`:1749`) | the home and the mounts | part B |
| `SessionController.claudeHomePath()` (`:2075-2077`) → `syncCodexLoginBack` (`:2115`), `syncGrokLoginBack` (`:2138`) | the read-back after a turn recomputes the home from the transcript | part B: returns the location the turn prepared |
| `SessionController.locateNativeTranscript` (`:3194-3218`) → `nativeTranscriptURL`, `transferPayloadInventory` | canonicalises `<dir>/claude-home`, which follows a link at that name | part B: the layout's existing homes, never resolved |
| `SessionController`, the `sessionStarted` arm (`:4370-4373`) | stores any `nativeTranscriptPath` the backend reports; only Codex reports one (Claude's and Grok's decoders send nil, `ClaudeStreamDecoder.swift:90`, `GrokStreamDecoder.swift:96`) | part B: kept only inside the home |
| `SessionController`, `:2929` and `:2971` | clear the stored `nativeTranscriptPath` | unchanged |
| `AppStore.hydrangeaLaneNativeTranscript` (`AppStore.swift:26585-26607`) | Codex: the stored path if the file exists | part D: the controller's contained path |
| `AppStore.resolveTransferPayloadDestinations` (`:28575-28612`) and `HydrangeaSessionResuscitator.nativeDestination` (`HydrangeaSessionResuscitator.swift:725-746`, which delegates to it) | arriving Claude native transcripts go to `<root>/<id>/claude-home/projects/<dir>/<sid>.jsonl` | **unchanged** (H2-D5): after H2 that location is visible to no container; the first turn moves it |
| `AppStore.deleteProject` (`:8255-8259`), `AppStore.deleteSession(_:)` (`:17957-17960`) | remove `<root>/<id>` and its archive | part D adds the removal of the shared home |
| `AppStore.createSession`, the unwinding when no plugin serves the backend (`:15257`) | removes the new session directory by path | unchanged: no turn has run, so no shared home exists (H2-D54) |
| `AppStore.discardTransferredSession` (`:28657`) | removes an inbound transfer's session directory by path | unchanged; a shared home for that id can exist only if the same id had a moved home on this Mac before, and it is left in place and reported by landing 2's part I (H2-D54) |
| `AppStore.workerTokenTally` (`:14780`), `AppStore.workerLockEvents` (`:14855`) | `restoreForHydration(sessionDir:)` of the transcript's directory | unchanged: they read the session directory, which does not move |
| `AppStore.transcriptEvents` (`:29676`), `AppStore.transcriptSource` (`:29742`) | the session directory as the transcript's parent | unchanged, for the same reason |
| `AppStore.moveProject` (`:8598-8599`) | rewrites `native_transcript_path` by the project root's prefix (`ProjectRelocator.rewrite`) | unchanged: it refuses control projects (`:8464`), and no home lies under a project root, so a shared home's path never matches |
| `SessionTranscriptPathRepair` (R1), `Storage/SessionTranscriptPathRepair.swift:216-226` | rebases `native_transcript_path` by the sessions root's prefix, a home under `.control-homes/<id>` included (section 3.2.3) | unchanged; part B's containment (section 3.3.8) applies to what it writes |
| `AppStore+SessionOrphanInventory.swift:25-26` | derives the roots to scan from the rows | landing 2, part I passes the shared area as well |
| `DataRootFormatVersion.verdict(forSessionDirectory:)` (`DataRootFormatVersion.swift:54-64`) | takes the transcript's grandparent as the sessions root | unchanged (transcripts do not move); H2-G0 calls it (section 3.3.15) |
| `ClaudeCredentialBroker.swift:202`, `ClaudeLoginKeychain.swift:114` | read `CLAUDE_CONFIG_DIR` from the spec's environment | unchanged: they follow whatever home the spec names |
| `AppStore+HydrangeaGate.hydrangeaGateCredentialPaths` (`AppStore+HydrangeaGate.swift:216-225`) | canonicalises `<dir>/claude-home` for trace rules | part B |
| `SessionStorageArchiver` prune (`SessionStorageArchiver.swift:285`, `:294`), `archiveURL` (`:190`), member exclusions (`isExcludedArchiveMember`, `:106-110`; the member walk, `:573-574`) | Codex runtime under `<dir>/claude-home/.codex`; archive exclusions under `claude-home/` | landing 2, part H |
| `SessionOrphanInventory` probe (`SessionOrphanInventory.swift:215`) | `claude-home` = native history, anything else = other content | landing 2, part I |
| `StorageRelocator` | copies or renames the whole sessions root | unchanged: the shared area is inside it |

The orphan inventory and the integrity scan of old and new builds ignore `.control-homes`: `sessionID(forStorageEntry:)` returns
nil for a dot-name without one of the archiver's transient suffixes (`SessionStorageArchiver+Transaction.swift:113`).

#### 3.2.3 Persisted state

| State | Records | After H2 |
|---|---|---|
| `sessions.transcript_path` | `<root>/<id>/transcript.jsonl` | unchanged: transcripts do not move |
| `sessions.native_transcript_path` | Codex's rollout path inside the home | rewritten by prefix when the home moves (part B); also refreshed by the next `sessionStarted`, which re-reports the path |
| Transfer manifests and checkpoint localisation | copy `native_transcript_path` (`GRDBMetadataStore.swift:2046`; `AppStore.swift:104`; `AppStore+Transfer.swift:84`, `:148-151`; `AppStore+HydrangeaNode.swift:3007-3069`) | after a move the shared-home prefix (`<root>/.control-homes/<id>/…`) travels to peers; not a security issue once the reported path is contained, but unhandled (open point 15) |
| Step checkpoints | `native.relativePath`, relative to the home | unaffected |
| Archives | members `<id>/…`, the home as `<id>/claude-home/…` | format unchanged; a moved session's archive holds the marker and no home |
| `format-version.json` | the highest data-root format stamped | 2 from the first H2 launch (part K, section 3.3.13); a build that knows only 1 and has the guard opens the root read-only, which stops every turn only in a build that also carries H2-G0 (section 3.3.15) |
| `sessions-link-scan-v1.json` (new, beside it in the data root) | that the one-time scan of the sessions root completed | written by part K's scan (section 3.3.14) |

**A finding outside H2, now item R1.** Moving Chat Storage never rewrote `transcript_path` in the table `session` (no `UPDATE` of that column
existed; rows load verbatim, `GRDBMetadataStore.swift:3388`; hydration skips a missing file, `AppStore.swift:6242`). So every chat
older than the move did not open, and the integrity scan flagged it missing and re-created the old root, which blocked "Move Back".
R1 was committed in `005d82678` on 2026-11-16 and is not part of H2 (H2-D47); section 2A is its full record. As built,
`AppStore.repairRelocatedSessionTranscriptPaths()` (`AppStore+SessionPathRepair.swift`) runs at every launch in
`loadSessions(deferringStartupMaintenance:)`, before session rows are read (`AppStore.swift:4929`), and is skipped in a read-only data
root. It looks only at the rows the store's candidate query returns (a non-empty stored path outside the registered root, not a
tombstone, a known backend). Its planner, `SessionTranscriptPathRepair` (`Sources/NucleicCore/Storage/SessionTranscriptPathRepair.swift`):
- rebases a row's `transcript_path` onto `<registered root>/<session id>/<same file name>` only when neither the stored transcript file
  nor the stored archive `<stored root>/<id>.tar.gz` exists (a bare `<id>` directory left at the stored place does not count), the
  stored root's volume is not merely unmounted (row reason `storedVolumeAbsent`), and the session exists at the current root: its
  directory **and** its file, or its archive;
- rebases `native_transcript_path` by root prefix when the stored native file is gone and the rebased one exists, which also works for a
  home under `<root>/.control-homes/<id>`, since only the root prefix changes;
- writes each row, in one transaction, by a compare-and-set on both stored paths (`UPDATE session SET transcript_path = ?,
  native_transcript_path = ? WHERE id = ? AND transcript_path = ? AND native_transcript_path IS ?`; the table is `session`), so a
  concurrent save is never overwritten, after appending the old and new values to `<data root>/session-path-repair.jsonl`;
- and the integrity scan no longer re-creates a missing sessions root.

**What H2 can rely on.** A row R1 repaired has exactly the shape H2 requires: the transcript's directory is `<registered root>/<id>`,
in the string form `createSession` writes, so the rule of sections 3.3.1 and 3.3.6 holds for it and turn setup sees it like any
other row; a repaired `native_transcript_path` is a path under the registered root, so section 3.3.8's containment applies to it
unchanged. R1 leaves `StorageRelocator.plan` alone, which part C edits.

**What H2 still handles itself.** (1) The rows R1 never rewrites: an old file that still exists (a leftover copy, a deliberate second
root), a directory not named `<id>` (the standby shape), storage at neither place (an unmounted drive, lost data); the first two are
section 3.3.6's rows (same volume works, another volume `.otherVolume`, not `<id>` `.notSessionStorage`), the last never reaches turn
setup. (2) R1 changes rows only, never homes or markers: a Chat Storage move that crosses volumes changes a home's device and
inode, so a *moving* marker found after such a move carries a stale identity, which rows HS7 and HS8b already treat as foreign (the
home is set aside, kept, and a fresh one made; section 3.3.3); the *shared* marker records no identity and is unaffected. (3) R1 never runs in a read-only data root, so H2's checks on a row
make no assumption that the repair has happened.

### 3.3 Rules

#### 3.3.1 Names

| Name | Value | Use |
|---|---|---|
| Shared area | `<registered root>/.control-homes`, mode 0700 | created by part A at a shared turn's setup; the shared container's only mount from the sessions root |
| Shared home | `<registered root>/.control-homes/<id>` | the home of a control session after H2 |
| Set-aside area | `<registered root>/.control-homes/.superseded`, mode 0700 | foreign or left-behind entries of the shared area, as `<id>-<UTC ms>-<8 hex>`; addressed only through a descriptor (section 3.3.5) |
| Session-directory home | `<session directory>/claude-home` | the home of every per-session session, and of every control session not yet moved |
| Older copy | `<session directory>/.home-superseded-<UTC ms>-<8 hex>` | a session-directory home set aside after a downgrade |
| Marker | `<session directory>/.home-zone` | section 3.3.2 |
| Marker key | `<data root>/Secrets/session-home-marker.key` | section 3.3.2 |

"Registered root" is the sessions root the app resolved at launch (`ResolvedStorageLocations.sessions`), canonicalised once. The
session directory of a row is its transcript's own directory, which must be named `<id>` (section 3.3.6).

An id is a **safe component** when it is non-empty, not `.` or `..`, holds no `/` and no NUL, and is at most 255 UTF-8 bytes.

#### 3.3.2 The marker

The marker records which home is real. It lives in the session directory, which no container can write once H2 is in, and it is
the only thing that decides provenance: H2 never decides which home is real from which directories exist. Until a session's first
H2 turn, though, its directory is exactly what old-layout shared containers could write (today's shared spec mounts the whole
sessions root read-write, `SessionController.swift:1688-1690`), so every session directory that exists at the update may already
hold a `.home-zone` with any content, and an older build running at the same time or a tampered archive can bring one later. The
marker is therefore **signed** with a host key no container has been able to read, and a marker that fails the check decides
nothing (H2-D30).

- **File:** `<session directory>/.home-zone`, a regular file, mode 0600, at most 4,096 bytes.
- **Format:** one JSON object followed by a newline, written with sorted keys:
  - `{"device":"<decimal>","inode":"<decimal>","mac":"<base64>","session":"<id>","state":"moving-to-shared-control","version":1}`
  - `{"mac":"<base64>","session":"<id>","state":"shared-control","version":1}`

  `session` is the session id (`SessionID.rawValue`). `device` and `inode` are JSON strings holding the decimal `UInt64` value,
  written with `String(_:)` and read back with `UInt64(_:)`, so a 64-bit identity (macOS `st_dev` is sign-extended from `Int32`)
  never passes through a `Double` (H2-D37). `mac` is the standard base64 (with padding, 44 characters) of the 32-byte
  HMAC-SHA256, under the marker key, of the **signed message**: the UTF-8 bytes of `nucleic-home-zone` and a newline, followed by
  five fields in this order, each written as its UTF-8 byte count in decimal, a colon, its bytes and a newline: the version
  (decimal), the session id, the state, the device and the inode (both empty for the shared state). The length prefixes make the
  framing unambiguous whatever bytes an id holds. HMAC-SHA256 comes from CryptoKit on Apple platforms and swift-crypto elsewhere,
  which NucleicCore already imports (`SessionStorageArchiver.swift:2-6`).
- **What the signature binds.** The session id and every state field. A marker copied from another session's directory fails
  (its `session` differs, and the signed message holds the id). A marker whose state or identity was edited fails. A genuine older
  marker of the **same** session replayed into its directory verifies; only an older build's agent running at the same time (the
  session directory is host-only after H2) or the restore of the session's own older archive can do that. It is harmless in the
  sense that matters: nothing planted is adopted and nothing is deleted. A replayed *shared* marker with no shared home gives row
  HS12 or HS13; a replayed *moving* marker whose identity matches the shared home gives HS6 or HS8a; one whose identity does not
  match (the home was re-created since) gives HS7, which sets the real shared home aside (kept, not deleted) and makes a fresh one.
- **Verification**, in this order: the entry is read (below); it must parse as one JSON object with `version` (an integer),
  `session`, `state` and `mac` (strings); `session` must equal this session's id; `mac` must decode to 32 bytes and verify with
  `HMAC<SHA256>.isValidAuthenticationCode(_:authenticating:using:)`, which compares in constant time, over the signed message
  rebuilt from the parsed fields. Only then are `version` and `state` interpreted: version 1 with a known state (and, for
  *moving*, two decimal `UInt64` strings) is the marker; anything else that verified came from a build that signs with this key
  and understands more, so it is treated as a newer marker. Every future version keeps this signing rule, so an older build can
  always tell a newer marker from a forged one.
- **The marker key.** 32 random bytes in `<data root>/Secrets/session-home-marker.key` (`NucleicPaths.secretsDirectory`,
  `NucleicPaths.swift:86`), mode 0600, inside the owner-only `Secrets` directory (created 0700 by `SecretFile.createDirectory(at:)`
  when absent). It is a file, not a Keychain item: on macOS every channel shares the data root but not the Keychain backend
  (`KeychainOwnedAccess.swift:55-64`), and a per-channel key would turn every switch between channels into set-aside churn.
  `SessionStorageLayout.loadOrCreateMarkerKey(secretsDirectory:)` (part A) is called once per process by `AppStore.init` (part D):
  - present: read with `SessionFileOpen.readRegularFile(_:limit: 32)` (no link followed, no block on a special file); it is
    usable only when it is a regular file of exactly 32 bytes;
  - absent: 32 bytes from the system random generator are written to an exclusive temporary file
    `.session-home-marker.key.<UUID>.tmp` in `Secrets` (`SessionFileOpen.createExclusive(_:mode: 0o600)`, all bytes, `fsync`,
    `close`), then published with `link(temporary, final)`, which creates the final name only if it does not exist and never
    shows a partial file; the temporary name is unlinked and the directory synced. When two app processes (two channels) create it
    at once, both `link` calls race and exactly one succeeds; the other gets `EEXIST`, unlinks its temporary file and reads the
    winner's key, so both use the same bytes;
  - anything else (a link, a directory, a file of another length, an I/O error, a failed `link` other than `EEXIST`): the key is
    unavailable (nil) and one log line is written (section 3.3.12).

  On Windows each channel has its own data root and `nucleic-hostd` is single-instance per channel (`Hostd.swift:20-27`), so there
  is no cross-process race: an absent key is written with `SecretFile.write`, which applies the owner-only DACL.
- **Who could ever have read or written the key.** It does not exist before the first launch of an H2 build, so nothing before
  the update could read it. The data root lies outside every container's mounts, unless a project's own root or worktree base
  contains it (a sandboxed project rooted at the home folder or at `~/Library`, or a control project whose custom worktree base is
  such a folder). From H2 on the mount guard refuses every such turn: it checks every mount of a session container and every
  folder a session VM shares (section 3.3.7). A scratch container started by the `linux_container` tool gets the key only if one of
  its mounts covers the data root; from H3 landing 1's part G (which lands before H2) its mounts are taken only from its parent
  session container's mount roots, which the guard has checked, so it cannot either. What the guard does not see, and this
  sentence therefore does not cover, is listed in section 3.3.7: leased workspaces served to a peer, the runner daemon on another
  host, and the VM engine's own provisioning shares; none of them takes a mount source from a project or a session. Two
  exposures remain and are stated, not closed: an older build running at the same time has no mount guard, so its container for
  such a project can read the key and sign markers (the older-build exposure of section 3.3.9, which the format bump of section
  3.3.13 narrows, for builds launched after the first H2 launch, to the turns a guard-aware build without H2-G0 still starts, and
  leaves whole for a build already running at the first H2 launch and for builds older than the guard); and a user who had
  such a project **before** the update gave that project's agent the whole data root (the database, every file-backed secret,
  `Secrets/` itself), so it could have planted a key file in advance, which the first H2 launch cannot tell from one another H2
  channel created. The marker's trust is then no weaker than the rest of that data root's; such a user can delete the key file once
  after moving the project, at the cost described next (open point 10).
- **A lost or replaced key.** If the user deletes `Secrets` or the key file, or restores the sessions root on a Mac (or into a data
  root) without the same key, a new key is created and every existing marker fails the check. A control chat whose home was already
  moved then finds its marker untrusted (removed) and its shared home unrecorded, which is row HS4: the shared home is set aside into
  the set-aside area as foreign and a fresh home is made. The user loses, for that chat, the agent's own home state: its native
  history (Claude's `--resume` and Codex's `thread/resume` start a new native session), agent memory, plugins installed from inside
  the home, and settings the agent changed. The chat's canonical transcript in its session directory is untouched, and nothing is
  deleted. Recovery by hand, per chat: quit the app, remove the fresh `<root>/.control-homes/<id>`, rename the newest
  `<root>/.control-homes/.superseded/<id>-*` to `<root>/<id>/claude-home`, relaunch; the next turn is row HS1 and moves it in again
  under a newly signed marker. Per-session chats are unaffected (they have no marker). Drill H2-O13 exercises this; open point 8.
- **States.** *Absent* (no file, or an untrusted marker, below): the session-directory home is the authority, or there is none yet.
  *Moving*: a move into the shared area has started; `device` and `inode` are the identity of the session-directory home being moved
  (`fstat` of a descriptor on it; a rename keeps the identity). *Shared*: the shared home is the authority.
- **Unknown keys** are ignored. A marker is **untrusted** when:
  - the entry is not a regular file, or is larger than 4,096 bytes;
  - it does not parse, or lacks a required key;
  - its `session` is not this session's id;
  - its `mac` does not verify.

  An untrusted marker was written by no H2 build that holds this key: it was planted before the update, by an older build running
  at the same time, carried in a tampered archive, or signed under a lost key. `prepareHome` removes it (`removeEntry`, or, when it
  is a directory, a rename within the session directory to `.home-zone-superseded-<UTC ms>-<8 hex>`), notes `untrustedMarker`, and
  chooses the row as if the marker were absent. `existingHomes`, which never changes anything, treats it as absent and leaves it.
  Only an authenticated marker that is not version 1 with a known state refuses the turn with `HomeRefusal.homeRecord`, and nothing
  is moved (H2-D20): that comes from a newer build. When the marker key is unavailable, every shared turn, and every per-session
  turn that finds a marker, refuses `.homeRecord`; `existingHomes` then returns only the session-directory home.
- **Who writes it:** only `SessionStorageLayout.prepareHome` (moving, then shared; removal in table HP), and in landing 2 the
  settings action of part J (removal). Only `prepareHome` and `existingHomes` read it.
- **How it is read:** `SessionFileOpen.readRegularFile(_:limit: 4096)` from H1-0: no link followed at the name, no block on a
  special file, the decision taken on the opened descriptor.
- **How it is written (POSIX):** an exclusive temporary file `.home-zone.<UUID>.tmp` in the session directory, its name built by
  the layout (not by `SessionFileOpen.temporaryPath(besides:)`, which would give `..home-zone.<UUID>.tmp`), through
  `SessionFileOpen.createExclusive(_:mode: 0o600)`; all bytes written; `fsync` of the file; `close`;
  `SessionFileOpen.replaceEntry(from:to:)` over `.home-zone`; `fsync` of the session directory's descriptor. On Windows:
  `SessionFileOpen.writeNewFile(_:contents:)` (its atomic write) with no `fsync` (section 3.3.9).
- **How it is removed:** `SessionFileOpen.removeEntry(_:)` (an `unlink`, never recursive), then `fsync` of the session directory.
  On Windows `removeEntry` is `FileManager.removeItem`, which is recursive (`SessionFileOpen.swift:361-364`), so the Windows branch
  checks that the entry is not a directory before calling it.
- Each run of `prepareHome` first unlinks leftover `.home-zone.*.tmp` regular files or links in the session directory (never a
  directory, never recursively).
- The marker is archived and restored with the session directory, so an archive of a moved session restores consistently while
  its shared home stays live.

#### 3.3.3 Preparing a home for a shared turn

`prepareHome(…, zone: .sharedControl)` runs at turn setup, in `containerSpec`, before anything else uses the home, on every turn
(prewarm included). It decides from the marker and the kinds of two entries:

- the session-directory home: *dir* (a real directory of this user, judged by `fstat` of a no-follow descriptor), *absent*, a
  *link*, or *other* (a file, a FIFO, a socket, a device, a directory of another user);
- the shared home: *dir*, *absent*, or *not a dir* (anything else, links included).

**Preliminary steps, in order** (any refusal stops the turn; nothing is moved):
1. The transcript's directory must be named `<id>` and `<id>` must be a safe component, else `.notSessionStorage`.
2. The session directory: a real directory of this user, created (mode 0700) when absent; a link or another kind refuses with
   `.sessionDirectory` (E1's rule).
3. For the shared target, the session directory must be on the same device as the registered root, else `.otherVolume`
   (section 3.3.6).
4. The shared area: created 0700 when absent. If the entry is not a directory (a link or a file, which a pre-H2 agent could have
   planted), it is unlinked (never followed) and created, noted `nonDirectorySharedArea`. A directory of another user, or one on
   another device than the root, refuses with `.sharedArea`. Its mode is reset to 0700 through its descriptor.
5. Leftover marker temporary files are unlinked. The marker is read and authenticated (section 3.3.2). An untrusted marker is
   removed, noted `untrustedMarker`, and counts as absent. An authenticated marker of another version, or an unavailable key,
   refuses with `.homeRecord`.
6. A link at the session-directory home is unlinked (never followed), noted `linkAtSessionDirectoryHome`, and the entry counts
   as absent. Any other non-directory there (a file, a FIFO, a socket, a device, or a directory of another user), which a pre-H2
   agent or an older build could have planted, is renamed within the session directory to an older-copy name
   `.home-superseded-<UTC ms>-<8 hex>` (the session directory is host-only after H2, so the rename cannot be redirected), noted
   `nonDirectoryAtSessionDirectoryHome`, and counts as absent. This replaces E1's refusal with `.home`, which would have refused
   every turn of that chat for good.
7. A shared home that is not a directory is set aside into the set-aside area (a rename moves the entry itself, never its target),
   noted `foreignSharedEntry`, and counts as absent.

**The move sequence** (used by several rows):
1. Write the marker *moving* with the session-directory home's identity, durably.
2. Rename the session-directory home to the shared home **without replacing**, between the session directory's and the shared
   area's descriptors. On macOS: `renameatx_np(…, RENAME_EXCL)`. Where the volume does not support it (`ENOTSUP` or `EINVAL`, as on
   exFAT, msdos and many network volumes, to which Chat Storage can be relocated), and always on Linux (H2-D10): `fstatat` must
   find the target absent, then a plain `renameat` (H2-D34). The fault point `beforeHomeRename` comes before the first of these
   calls (before the absence check on the fallback), and `beforeFallbackRename` between the absence check and `renameat`. The
   fallback is safe: in the window between the check and the rename a sibling can create something at the target, and the rename
   then either replaces an **empty directory** (nothing is lost, and the home that lands there is the real one, with the marker's
   identity), or fails with `ENOTEMPTY` (a non-empty directory) or `ENOTDIR` (a link or a file, since a directory cannot replace a
   non-directory). `EEXIST`, `ENOTEMPTY` and `ENOTDIR` all mean "destination exists". A sibling gains nothing it does not already
   have: after H2 it can write every shared home anyway. On Windows, `FileManager.moveItem`, which fails when the destination
   exists, after a volume check (section 3.3.9).
   - Destination exists (a shared home appeared): set it aside (foreign) and retry once; a second failure refuses `.moveFailed`.
   - Source missing (another process moved it): run the whole table once more from the top; a second miss refuses `.moveFailed`.
   - Cross-device: refuse `.otherVolume`. Any other failure: refuse `.moveFailed`. Nothing is removed in any of these cases.
3. `fsync` of the shared area and of the session directory.
4. Write the marker *shared*, durably.

**Table HS: the shared target.** Rows are checked top to bottom after the preliminary steps.

| # | Marker | Session-directory home | Shared home | Action | Outcome |
|---|---|---|---|---|---|
| HS1 | absent | dir | absent | the move sequence | `.moved` |
| HS2 | absent | dir | dir | set the shared home aside (foreign), then the move sequence | `.moved`, note `foreignSharedEntry` |
| HS3 | absent | absent | absent | create the session-directory home (0700), then the move sequence | `.created` |
| HS4 | absent | absent | dir | set the shared home aside (foreign), then as HS3 | `.created`, note `foreignSharedEntry` |
| HS5 | moving | dir | absent | the move sequence (step 1 rewrites the identity) | `.moved` |
| HS6 | moving | absent | dir, identity equal to the marker's | write the marker *shared* | `.completedInterruptedMove` |
| HS7 | moving | absent | dir, identity different | set it aside (foreign), then as HS3 | `.created`, note `foreignSharedEntry` |
| HS8a | moving | dir | dir, identity equal to the marker's | rename the session-directory home to an older copy in the session directory, then write the marker *shared* | `.completedInterruptedMove`, note `olderSessionDirectoryCopy` |
| HS8b | moving | dir | dir, identity different | set the shared home aside (foreign), then the move sequence | `.moved`, note `foreignSharedEntry` |
| HS9 | moving | absent | absent | as HS3 | `.freshAfterLoss` |
| HS10 | shared | absent | dir | none | `.inPlace` |
| HS11 | shared | dir | dir | rename the session-directory home to an older copy in the session directory (decision H2-D40) | `.inPlace`, note `olderSessionDirectoryCopy` |
| HS12 | shared | dir | absent | the move sequence: the session-directory copy becomes the home again (H2-D21) | `.moved` |
| HS13 | shared | absent | absent | as HS3 | `.freshAfterLoss` |

Every row ends with the shared home a real directory of this user. Part B then runs E1's `verifiedHome` on the pair (shared area,
`<id>`): E1's identity re-checks before each host-side step apply to that pair unchanged.

Why HS6 compares identities: between the rename and the second marker write, a sibling in the shared container could rename the
real shared home away and put its own directory at the name. The identity in the *moving* marker catches that: a directory found
there with another identity is set aside, never adopted. A cross-volume relocation between a crash and the next turn would also
change the identity; the real home is then set aside (kept, not deleted) and a fresh one made.

Why HS8 is split by identity (H2-D31): after a crash between the rename and the second marker write, something can re-create
`<session directory>/claude-home` before the next H2 turn (an older build re-seeding it, the transfer importer or resuscitator
writing an arrival there by path, H2-D5). The shared home then still carries the marker's identity and is the real one, so it
stays the home and the re-created session-directory copy becomes an older copy (HS8a). Only a shared home with another identity is
foreign (HS8b).

**Table HC: every crash point of the move sequence**, and what the next turn's setup finds. "Power loss" means the operating
system did not persist the last unsynced step.

| Crash point | State left | Next turn |
|---|---|---|
| before step 1 | unchanged | the same row again |
| inside step 1, before its rename | marker unchanged, a `.home-zone.*.tmp` file | the temporary file is unlinked; the same row again |
| after step 1, before step 2 | marker *moving*, home still in the session directory | HS5: the move is redone |
| after step 2, before step 3 (or power loss after step 2) | marker *moving*; the home either still in the session directory or in the shared area with the marker's identity | HS5 or HS6 |
| after step 3, before step 4 | marker *moving*, shared home with the marker's identity | HS6 (or HS8a when a session-directory home re-appeared meanwhile): the marker becomes *shared* |
| inside step 4, before its rename | as above plus a temporary file | the temporary file is unlinked; HS6 |
| after step 4 (power loss before the directory `fsync`) | marker *shared*, or *moving* again after the loss | HS10 or HS6 |
| during a set-aside rename | the entry either in place or in the set-aside area | the same row again, or the row without that entry |
| during HS11's rename to an older copy | the session-directory home either in place or renamed | HS11 again, or HS10 |
| during HS8a's rename to an older copy, or before its marker write | marker *moving*; the session-directory home in place or renamed | HS8a again, or HS6 |
| while removing an untrusted marker | the untrusted entry in place or gone | it is removed again; the same row |

**The cases named in the supervisor's brief:**
- *A marker planted before the update* (today any shared-container agent can write every session directory), or by an older build
  running at the same time, or carried in a tampered archive: it does not verify, so it is removed and the row is chosen as if it
  were absent. A `.control-homes/<id>` planted beside it is set aside by HS2 or HS4. A non-file at `.home-zone` is moved aside
  rather than refusing the turn, so no planted marker can lock a chat out.
- *A `.control-homes/<id>` planted before the update.* Today's builds let any shared-container agent create it. At that session's
  first H2 turn the marker is absent: HS2 or HS4 sets it aside and the real home moves in. Logged.
- *A planted `.control-homes` that is a link or a file.* Preliminary step 4 unlinks the entry itself and creates the directory.
  The link's target is never touched.
- *Downgrade to an older build and back.* The older build does not know the marker or the shared area. It seeds a fresh
  `claude-home` in the session directory, runs without the native history, mounts the whole root again while it runs (section
  3.3.9), and deletes nothing it does not know. Back on H2: HS11 keeps the shared home and sets the older copy aside (H2-D40). With
  the format bump an older build that knows the guard opens read-only (section 3.3.13), so this case arises for a build older than
  the guard, for one that was already running at H2's first launch, for a user who lowers `format-version.json` by hand, and for
  the turns a guard-aware build without H2-G0 still starts on its unchecked paths (section 3.3.13).
- *The Codex rollout path stored per session.* After a move, part B rewrites `sessions.native_transcript_path` by prefix (from the
  old home path to the new). After a downgrade the older build stores a session-directory path again; back on H2 that path is not
  inside the current home, so it is treated as absent (section 3.3.8) and the next `sessionStarted` reports the right one. The lane
  loses one turn at most.
- *A session whose directory has no marker while its home was already moved by a crash.* Under this order it cannot happen: the
  *moving* marker is durable (file and directory synced) before the rename is issued. If disk damage or a person removes the marker
  anyway, or the marker key is lost so that the marker no longer verifies (section 3.3.2), HS4 applies: the genuine shared home is
  set aside inside the shared area (kept, not deleted) and a fresh home is made.

**Two processes at once.** Two H2-aware processes preparing the same session (two channels with H2 on one Mac) race with no lock.
They never delete the home, but one copy may be set aside: the rename never replaces, a missing source re-runs the table, and both
sign with the same key; yet process P2 can evaluate HS3 just after P1's rename, create a second session-directory home, overwrite
P1's *moving* marker with its own identity, meet "destination exists", and set P1's live shared home aside as foreign. Nothing is
deleted; the set-aside copy is recoverable by hand. Within one process turns are serialised: `containerSpec` is synchronous on the
controller's actor (`SessionController.swift:62`, `:1439`, `:1874` at `f21ac7ec7`). A `flock` on the session directory's descriptor would close
this; it is not in H2 (H2-D36, open point 16).

#### 3.3.4 Preparing a home for a per-session turn

`prepareHome(…, zone: .sessionDirectory)`. Preliminary steps 1, 2, 5 and 6 of section 3.3.3 apply. The shared area is neither
created nor examined unless an authenticated marker is present. A forged marker in an isolated session's directory is untrusted,
removed at step 5, and the row is HP1, so it can never point that session's reads at a home in the shared area.

| # | Marker | Action | Outcome |
|---|---|---|---|
| HP1 | absent | the session-directory home in place; created (0700) when absent | `.inPlace` or `.created` |
| HP2 | moving or shared | the session left the shared container: a shared home (any kind) is set aside into the set-aside area; the marker is removed; then HP1 | as HP1, note `leftSharedControl` when something was set aside |

HP2 is the one-way rule (H2-D4). It is unreachable from product code today: `perSessionContainers` cannot be changed in the UI
(`Sheets.swift:423-432`) and `moveProject` refuses control projects (`AppStore.swift:8428-8435`). It is specified so that a later
change cannot carry a sibling-written home into an isolated container. **What the user loses:** the agent's own memory of that
chat (its native history) and anything else in that home; the chat's transcript is untouched. **How they are told:** part B adds
one notice to the turn through the existing `sessionHomeNoticeForTurn`: "This chat now runs in its own container and starts with a
fresh agent home; the agent's earlier memory of this chat was set aside and is not carried over. The chat itself is unchanged."
The set-aside copy stays in the set-aside area until the chat is deleted. A crash between the set-aside and the marker removal
leaves a marker with no shared home, which HP2 handles again.

The only reachable zone change is the other direction: `convertProjectToControl` turns a sandboxed project into a control project,
and its existing chats move at their first turn by table HS.

#### 3.3.5 Set-aside, removal and the private work directory

- **A foreign or left-behind shared home** is renamed, without replacing, into the set-aside area as `<id>-<UTC ms>-<8 hex>`. It
  never enters a session directory (H2-D3). The set-aside area lies inside the shared container's mount, so a sibling can replace it
  at any time (unlike `.control-homes` itself, which is the mount's root). It is therefore addressed only through a descriptor
  (H2-D32): `openat(sharedAreaFd, ".superseded", O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)`, created with
  `mkdirat(sharedAreaFd, ".superseded", 0700)` when absent, and accepted only when `fstat` of that descriptor shows a directory of
  this user on the shared area's device. A link or non-directory at the name (the open fails with `ELOOP` or `ENOTDIR`) is unlinked
  (`unlinkat`, never followed) and the open retried once; a second failure refuses `.sharedArea`. Every rename into it
  (`renameat(…, setAsideFd, name)`, without replacing as in the move sequence) and every listing of it (removal step 3, landing 2's
  report) goes through that descriptor, so a swap after the open cannot redirect an entry outside the shared area.
- **An older session-directory copy** (HS11) is renamed within the session directory to `.home-superseded-<UTC ms>-<8 hex>`. It
  was already in the session directory.
- **The name's clock and suffix** come from the layout's injected `now` and `randomSuffix`; a collision retries once with a new
  suffix.
- **Removal for deletion** (`removeHomes(sessionID:log:)`, called by `deleteSession` and `deleteProject` after the session
  directory is removed):
  1. Open the shared area without following a link; absent means nothing to do.
  2. The shared home: absent, skip; not a directory, unlink it; a directory: take an operation directory from
     `SessionStorageWorkDirectory.beginOperation(sessionsRoot:)`, rename the shared home into it without replacing, then remove the
     tree descriptor-relative (below), and finally the operation directory itself (`unlinkat(workFd, <operation name>,
     AT_REMOVEDIR)`). In every case the call ends with the new `SessionStorageWorkDirectory.leaveOperationForSweep(_:)` (part A),
     which ends the bookkeeping, closes the operation's held descriptor (which releases its `flock`) and removes nothing; if the
     removal stopped, the operation directory is left for the next start-up sweep. `endOperation` is not used for a tree a guest has
     seen: it would remove the tree at once with H1-0's walk, whose depth fallback (before part A changes it, below) goes by path.
     On a volume without `flock` the sweep removes nothing (section 2.13, point 17), so there a stopped removal stays until the user
     removes it (open point 23).
  3. The same for every entry, listed through the set-aside area's descriptor, whose name starts with `<id>-`.
  4. If the rename into the work directory fails across devices, the tree is removed in place, descriptor-relative.
- **What a guest's open handles do.** A guest that still holds a descriptor or a working directory inside a tree H2 renames into the
  work directory may keep using it (virtiofs may keep a guest's open directory working by inode; unverified). It can read and write
  files it already holds open, and while a directory it holds is not yet removed it can create entries there or swap a subdirectory
  for a link. The removal below never follows such a link, and a directory that gains entries during the walk is listed again once
  when its own removal fails with `ENOTEMPTY`; if it fails again the removal stops and the rest is left for the sweep. Once a
  directory is removed the guest can create nothing in it. Files the guest still holds open stay allocated, reachable from no host
  path, until the guest closes them or its container stops.
- **The start-up sweep** (`SessionStorageWorkDirectory.sweepLocked`, `:679-692`, and `sweepEntry`, `:695-718`) removes leftover
  operation directories, H2's included. As H1-0 built it (`d8425c3b9`, section 2.4) it is already what H2 needs on POSIX, with one
  exception: it takes each leftover's `flock` without waiting, checks that the name still refers to the directory it locked, and
  removes the contents through `removeContents(ofDirectory:atPath:)` (`:517-590`), relative to descriptors and never following a
  link; `SessionStorageArchiver.removeCopy` is its Windows branch only (`:686-690`), and `end(_:)` (`:283-298`) uses the same walk.
  The exception is the walk's **depth fallback**: below `descriptorDepthLimit` (16 levels, `:129`) a sub-tree is removed by path
  (`removeDeepSubtree`, `:596-604`, which calls `SessionStorageArchiver.deleteTree`). The code justifies that only because no
  container can write the work directory. For a tree a guest has seen and may still hold open (a shared home H2 renamed there),
  the justification fails: a subdirectory swapped for a link below level 16 between `deleteTree`'s `lstat` and its listing would be
  followed. **Part A changes only that fallback** (H2-D52): at the bound the sub-tree is renamed, relative to descriptors, to the
  top of the tree being removed under a fresh name `.deep-<randomName()>` (`renameat(levelFd, name, topFd, newName)`, which moves
  the entry itself), and the walk lists the top again and removes it from there; the passes stop when a pass renames nothing, and
  after 64 passes the rest is left for the next sweep. Each pass lowers every remaining depth by at least 16 levels, so an honest
  tree of any depth the file system allows is removed in a few passes, and the walk never holds more than 16 descriptors. The sweep
  bodies (`sweepLocked`, `sweepEntry`) do not change. The rule that keeps an orphaned staged unpack is unchanged; it only reads,
  and the worst a guest can achieve through it is that a leftover is kept and logged. This also removes the work-directory case of
  section 2.13, point 29.
- **The descriptor-relative removal** (`SessionTreeRemoval.remove`, POSIX) reuses H1-0's walk rather than adding a second one
  (H2-D52): it opens the entry from the given directory with `O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, requires `fstat`
  to show a directory, runs the walk with the entry as its top, and then `unlinkat(directory, name, AT_REMOVEDIR)`. A non-directory
  at the name is `unlinkat(directory, name, 0)`. The walk, as H1-0 built it and as part A extends it: list through `fdopendir(dup(fd))`;
  for each child, `fstatat` with `AT_SYMLINK_NOFOLLOW`; a directory is opened with the same no-follow open and its identity compared
  with what `fstatat` saw; anything else is `unlinkat(fd, name, 0)`; a directory without owner permissions gets them through its own
  descriptor or `fchmodat(…, AT_SYMLINK_NOFOLLOW)`. Part A adds three things to it, each covered by a test: the depth fallback above;
  after a failed open, `fstatat` decides whether the entry is now a non-directory (unlinked) or a directory that cannot be opened
  (the removal stops), so no decision is taken from an errno; and a directory whose `unlinkat(…, AT_REMOVEDIR)` fails with
  `ENOTEMPTY` is walked once more, then the removal stops. An optional fault hook (`SessionHomeFaults`) is passed down for tests.
  There is no entry cap. On Windows: `FileManager.removeItem`, recursive by path (section 3.3.9).

Why the archiver's own removal is not used for these trees: `SessionStorageArchiver.deleteTree` walks by path
(`SessionStorageArchiver+Transaction.swift:564`), so a subdirectory swapped for a link between its `lstat` and its listing would be
followed. That is safe for the archiver's own copies, which no guest has seen, but not for a tree a guest may still hold open after
the rename, nor for the sweep that removes such a tree when H2's removal stopped (above); after part A the work directory never calls
it. The rest of H1 converts `deleteTree` for the archiver's other callers.

#### 3.3.6 Rows whose transcript is not in `<registered root>/<id>`

| Case (from the fact-finding pass) | How common | H2 behaviour |
|---|---|---|
| The transcript's directory is not named `<id>` (the standby preparation's `$TMPDIR/standby-preparation-<UUID>.jsonl`, `AppStore.swift:29284-29289`) | standby preparation only, which never builds a container spec for a sandboxed project (`AppStore+ProjectConvergence.swift:585-587`) | refused `.notSessionStorage`; never a host run |
| A row in another root on the **same volume** (a developer changed `NUCLEIC_DATA_DIR`) | developers only | works: the marker lives in the row's own directory, the shared home in the registered root's shared area, and the move is a rename |
| A row in another root on **another volume** | developers only | shared target: refused `.otherVolume`, with the notice "Session X: its private home folder cannot be used (the chat's storage is on another volume than Chat Storage), so the turn was not started." Per-session target: works (its home stays in its own directory) |
| A row left behind by moving Chat Storage | every user who moved Chat Storage, every older chat | repaired by R1 at launch, before H2's code reads the row (section 3.2.3). A row R1 leaves alone is one of the rows above, or its storage exists at neither place and it never reaches turn setup |

The behaviour of these rows is the supervisor's decision H2-D41, which the owner may overturn.

The shared container's mount is the registered root's shared area, not the parent of whichever session first created the
container, so it is the same for every session in the process.

#### 3.3.7 The mount guard

`ContainerMountGuard.refusal` runs in `containerSpec` directly before the spec is returned, for both kinds of session container. It
refuses the turn when any mount, other than the exempt ones, **equals, contains, or lies inside** a protected root. Part B passes it,
besides the spec's mounts, the folders the session's VMs would share (`SessionController.vmShareRoots`: the canonical project root and
worktree base) as read-write sources that are checked but not added to the spec (H2-D50).

- **Protected roots:** the data root (which holds the marker key, section 3.3.2); every root of `ResolvedStorageLocations` (Hydrangea
  copies, Chat Storage, containers, virtual machines, project data); the private work directory; and the host's own `~/.claude`,
  `~/.codex`, `~/.grok` and `~/.ssh`. The last four are the owner's answer to H2-Q5 on 2026-11-16 ("Also the login folders"): a
  sandboxed project whose folder equals, contains, or lies inside one of them is refused, a project at the home folder included.
  They are always protected; there is no setting.
- **Exempt, by exact canonical path only:** the session's own home mount (per-session), the shared area (shared), and the host
  plugin tree, the last only when its mount is read-only. The exemptions are taken from the same canonical strings `containerSpec`
  puts in its mounts (the plugin tree is `canon(~/.claude/plugins)`, `SessionController.swift:1684` at `f21ac7ec7`), never from a
  literal path: with `~/.claude` a link (dotfile managers do this), the protected root resolves to the link's target and the plugin
  mount lies inside it, so a literal `~/.claude/plugins` exemption would refuse every control turn of every backend. Exemptions are
  matched first, by exact string against the spec's own mount strings; only the remaining mounts are compared.
- **Comparison** (H2-D51; it replaces an earlier wording that said both sides went "through the same `realpath`
  (`GitWorktreeManager.canonical`)", which was wrong). `GitWorktreeManager.canonical` (`Git/WorktreeManager.swift:2077-2079`) is
  Foundation's `URL.resolvingSymlinksInPath`, not `realpath(3)`: on Darwin it resolves the links of a path that exists and then strips
  a leading `/private` (so `/private/var/x` and `/var/x` both come out as `/var/x`), and it leaves a path that does not exist exactly as
  written. So a protected root that does not exist when it is built (an absent `~/.grok`, a work directory before its first use)
  would keep an unresolved spelling, and a folder created later under a linked parent would then compare unequal to it. The guard
  therefore computes its own form, **for both sides, at every call, from the paths as given** (the spec's mount sources, and the
  protected roots as `ContainerMountProtectedRoots` holds them, which are not resolved when built):
  1. `GitOperationSafety.canonicalPathResolvingExistingPrefix(_:)` (`Git/GitOperationSafety.swift:248`, internal, used unconditionally
     by `WorktreeManager.swift:1791-1793`, so it compiles wherever NucleicCore does): `realpath(3)` of the longest prefix that exists,
     with the missing tail appended unchanged. `/var/x` and `/private/var/x` both give `/private/var/x`; for an absent `~/.grok` it
     gives the resolved home folder followed by `/.grok`.
  2. On macOS a leading `/System/Volumes/Data` is stripped, so a path spelled through the data volume (`/System/Volumes/Data/Users/…`)
     compares equal to its firmlinked spelling (`/Users/…`), which `realpath` does not unify (the rule of the project's note
     `ApplePlatformPathRuleFirmlinks`, from the first critic's report).
  3. Unicode canonical decomposition, and case folded on macOS and Windows (exact on Linux); ignoring case can only refuse more.

  Components are compared whole (`/a/bc` is not inside `/a/b`). Because both sides are resolved again at every call, a folder that is
  absent at one turn and present, or a link, at the next is compared in its form at that turn, never in a form cached from an earlier
  one. A component in the missing tail is compared as spelled; if it is later created as a link, the next call resolves it. A path
  inside a mount that passes also passes, and a path containing a protected root fails, whatever is created later: whole-component
  containment is transitive. The cost is one `realpath` per mount and per protected root per turn, about a dozen calls.
  The residual gap: a case-insensitive volume folds some non-ASCII characters its own way (U+017F folds to `s`), so two spellings the
  volume treats as one name could compare unequal. That matters only where a component beyond the shared, identically resolved
  prefix holds non-ASCII bytes; the names Nucleic adds to its roots (`Nucleic`, `sessions`, `Secrets`, `.claude`, …) are ASCII, but a
  user-chosen relocation target may not be (open point 17). The same applies to a missing tail, which `realpath` does not touch.
- **Messages** (no path): "Session X: a folder this chat's container would see holds Nucleic's own data, so the turn was not started.
  Move the project or its worktree folder elsewhere." and the same with "holds this Mac's own agent logins".
- **The relocation check** (part C): `StorageRelocator`'s private `plan(domain:source:destination:)` refuses a destination for any
  storage location that overlaps `ProjectCloner.controlBase` or the host login folders, with a new
  `StorageRelocationError.destinationVisibleToContainers`. Sandboxed non-control project roots are not checked when planning a move
  (the settings view has no project list); the turn-time guard refuses those (H2-D15).
- The guard cannot stop an older build's mounts. Nothing can (section 3.3.9).

**What the guard sees, and what H2 does about the rest** (H2-D50). Step 0 listed every place in `Sources` and `hydrangea` where a
mount or share source is chosen. The guard, placed in `containerSpec`, sees every mount of the two session container kinds and
nothing else. The engines (`ContainerizationWorkspaceEngine.swift:809-813`, `Container/Windows/WslcContainerEngine.swift:112`) apply
exactly `spec.mounts`; relayed sockets are single socket files, not directory mounts, and `agentHomeStaging` is a guest path only.

| Family | Where the source is chosen | Sources | H2 |
|---|---|---|---|
| Session containers, shared and per-session, prewarm included | `SessionController.containerSpec`, `SessionController.swift:1702`, `:1703`, `:1709`, `:1724` (shared), `:1747-1749`, `:1752` (per-session) | as section 3.2.1 | the guard (part C), called by part B |
| `linux_container` scratch containers | `NucleicPlatformTools.handleLinuxContainerCall`, `NucleicPlatformTools.swift:2578-2582` | the session's worktree; the repository's common `.git`, which `GitDirResolver.commonDirMount` (`Git/GitDirResolver.swift:57-64`) reads from an agent-writable `.git` file | **no H2 change; depends on H3 landing 1's part G.** That part (`ScratchContainerMounts.select`, H3 plan section 3.8) takes a scratch container's mounts only from the mount roots of its parent session container's spec and checks them with `realpath` just before the container starts. With H2 that spec has passed the guard, and every path inside a mount that passed also passes, so a scratch container can mount no protected folder. Without part G the common-directory mount is whatever folder an agent names, the data root included; H2's claim for scratch containers holds only with part G in, which by the owner's order of 2026-11-16 lands before H2. H2 adds no check in `NucleicPlatformTools.swift`, so it does not touch the region part G rewrites |
| Mac and Linux session VMs | `NucleicPlatformTools.vmMounts(worktree:)`, `:1668-1671`, used by every VM spec builder | `MacVMSpec.sessionShareDirectories(worktree:projectDirectories: vmShareRoots)`: the worktree, the canonical project root and the worktree base | the guard, through part B: the share roots are passed to the guard's call as extra read-write sources (above). For a per-session session they are the spec's own mounts; for a control session the project root lies inside `controlBase` (`convertProjectToControl` moves it there, `AppStore.swift:8325-8326`), so this only makes the rule independent of that fact. The worktree lies inside the worktree base. H3's part G turns `vmShareRoots` into `static func vmShareRoots(for:)` behind the same private property; part B reads the property |
| Leased workspaces | `hydrangea/Sources/HydrangeaWorkspaceRuntime/WorkspaceLeaseServer.swift:182-199` | the lease's own checkout tree, made by the lease server | **out of H2.** The source is a tree the lease server creates for a peer's request, not a project folder or a session; the guard does not check it. If a lease server's own checkout directory were placed inside a protected folder, a leased container or VM would see it; no setting places it there today |
| The runner daemon `hydrangead` | `hydrangea/Sources/HydrangeadCore/Runtime/HydrangeadSessionPlacement.swift:110-113` | the worktree and the session's credential home at a fixed guest path, on the runner's own host | **out of H2.** It runs on a runner host, not on the Mac whose sessions root H2 changes |
| The macOS VM engine's provisioning | `VZWorkspaceEngine+Provision.swift:657`, `:935`, `+MDMPolicyPass.swift:20`, `+ConsentGrant.swift:61` | engine-internal shares | **out of H2.** The engine chooses them; no project, session or agent names them |

**Host-run sessions.** Step 0 named, as an example of the gap, a host-run project rooted at the home folder whose scratch container
or VM would get the data root. At `f21ac7ec7` the controller offers the `linux_container` and VM tools only when `isSandboxed` holds
(`SessionController.swift:675-711`), which is the condition under which `containerSpec` builds a spec; a host run gets neither tool,
and a sandboxed project rooted at the home folder is refused by the guard before its turn starts. Part B pins this with a test
(`aHostRunIsOfferedNoContainerOrVMTools`), so that a later change offering the tools to host runs fails a test instead of reopening
the gap silently.

#### 3.3.8 Paths reported from inside a container

- **Codex `thread.path`** arrives as `sessionStarted.nativeTranscriptPath` from `thread/start` and `thread/resume`. For a sandboxed
  session, part B stores it only when `SessionStorageLayout.isLexicallyInside(path, directory: <this turn's home>)` holds; otherwise
  it stores nil and logs once per session. The check is lexical: the reported path must start with the home's path plus `/` and hold
  no empty, `.` or `..` component. It never resolves the reported path.
- **The Codex lane read** (`AppStore.hydrangeaLaneNativeTranscript`) uses `SessionController.containedCodexRolloutPath()`: the stored
  path, only if it is lexically inside one of the session's existing homes and
  `SessionStorageLayout.isRegularFileReachedWithoutLinks(_:inside:)` (part A) holds for it.
- **What lexical containment gives, and what it does not.** It stops every absolute path outside the home. It does not stop a link
  **inside** the home: a sibling can replace `.control-homes/<B>/.codex` with a link to `~`, and a stored path
  `<home>/.codex/.ssh/id_ed25519` is still lexically inside. `SessionFileOpen.inspectRegularFile` would not catch it either: its
  `O_NOFOLLOW` applies only to the last component, and links in intermediate components are followed (`SessionFileOpen.swift:155-158`).
  So `isRegularFileReachedWithoutLinks` walks instead: it opens the home's parent, then the home with
  `openat(parentFd, entry, O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)`, then each intermediate component of the relative path the same
  way from the previous descriptor, and the last with `O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC`, requiring `fstat` to show a regular
  file. Every step acts on a descriptor, so the walk itself has no window: a link present at any component when the walk passes it
  refuses the path. **The residual:** the lane then reads the file by path, so a link swapped in after the walk and before that read
  is followed. Closing it needs the read itself to go through the descriptor, which is H1b's work on the lane's read (and the rest of
  H1's for locate and undo, section 3.8); it is recorded as open point 14. On Windows the function is the lexical check plus
  `SessionFileOpen.inspectRegularFile`.
- **The Claude hook's `transcript_path`** reaches the plugin's step tracker. Part F (plugin, internal) passes it on only when it is
  lexically inside the run's config home (`CLAUDE_CONFIG_DIR` of the container spec, else the host rule of
  `ClaudeStepBoundary.localTranscriptPath`); otherwise the hook call is passed on with `transcriptPath` nil. This is lexical only: the
  plugin then reads the path by path, so a link inside the home is followed (H1b, the plugins' reads of native transcripts).
- **Not in H2:** the Codex plugin's live tail of the reported path and the lane's own read of the native file (H1b).

#### 3.3.9 Two builds at once, Windows, Linux

**Two builds at once on one Mac.** On macOS (and Linux) every channel shares one data root, `<Application Support>/Nucleic`
(`NucleicPaths.swift:37-55`). There is no single-instance check across bundle ids and no lock on the data root or the database. Each
channel runs its own shared container (`nucleic-control-beta`, `nucleic-control-canary`, …) in its own process from the shared
container store. So an older build (stable, RC, Beta, an older dev build) can run at the same time as an H2 build, **if it was
already running when H2 first launched on the Mac, or if it is older than the guard** (before 2026-10-26, which does not read the
format marker). An older build that knows the guard and is launched after H2's first launch opens read-only because of the format
bump (section 3.3.13): it refuses new messages and new chats, but unless it carries H2-G0 it still runs the turns its unchecked paths
start (section 3.3.13 lists them), each in its own whole-root shared container. While such a build runs, or runs such a turn:
- its shared container mounts the whole sessions root, the shared area included, plus every session directory, marker and archive;
- its agents can plant entries in the shared area (H2 sets them aside at the next turn) and re-seed session-directory homes (HS11
  sets them aside);
- if the same chat runs in both builds, H2 may move the session-directory home from under the older build's running agent; that
  agent then fails to find files by path or recreates a partial `claude-home`, which HS11 sets aside later. Nothing is deleted;
  native history written by the older build after the move ends up in the older copy, not in the home.

H2 gives no protection on that Mac while such a build runs, and **some of what that build's agents plant remains after it quits**,
as does what any shared-container agent planted before the update (every session directory was writable then). Part K's scan
(section 3.3.14) cleans the first kind of persistent state, once, at the first H2 launch:
- **Markers** (`.home-zone`) of any content: harmless from H2 on, because they fail the signature check and are removed (section
  3.3.2). Only a build holding the key could sign one, and no older build reads the key unless its container mounts the data root.
- **A non-directory at `<session directory>/claude-home`**: H2 renames it aside at that chat's next turn (preliminary step 6), so
  it no longer refuses every turn. (E1's rule refused `.home` for good; E1 is unshipped.)
- **Entries planted into the shared area**: set aside at the next turn (HS2, HS4, HS7, HS8b, step 7).
- **A session directory `<root>/<id>` replaced by a link** (or moved away and replaced): H1-0 closes only the file's own name
  (`SessionFileOpen.swift:36-39`); hydration and appends go through the parent, and E1's check refuses every turn of that chat with
  `.sessionDirectory`, for good. H2's turn setup does not undo it. Part K's one-time scan (owner's answer to H2-Q7) renames such a
  link, or any non-directory named like a session id, aside to a dot-name at the first H2 launch on the data root, so for a chat
  planted before that launch the symptom changes from "every turn refused" to "the chat's storage is missing" (section 3.3.14). What
  **remains**: an entry planted after the scan ran (by an older build still running at that first launch, or by a build older than
  the guard), and what the scan leaves by rule (a link at a name that is not exactly a session id). How the user gets out of those:
  quit the app, remove the link `<root>/<id>` by hand, and, if the real directory still exists under another name, rename it back.
- **Hooks, `settings.json` entries and `CLAUDE.md` planted into per-session homes** (an isolated session's own home was writable by
  every control agent before H2): this **remains**. They keep running inside that isolated container after H2; E1 strips only
  credential and endpoint keys. The owner chose H2-Q7's option (b), the scan, not option (c), which would have cleaned them; no
  slice cleans them (H2-D44).

The format-version bump (section 3.3.13) is the only mechanism that keeps an older build from running turns, and it acts only on
builds launched after the bump: the verdict is read once per process (`DataRootFormatVersion.verdict(forDataRoot:)` caches it in
`launchVerdicts`). In a build that exists today it stops the turns its checked entry points start and not the others; only builds
that carry H2-G0 (section 3.3.15) honour it at every turn start. No cheaper mechanism exists: a file left at `claude-home` would make
only E1-aware builds refuse that one session, and no shipped build contains E1.

On macOS no container outlives the app: every VM dies with the process, and launch reconcile drops the shared container's clones.
An update relaunches the app, so the first H2 turn always creates the shared container with the new mount.

**Windows.** Each channel has its own data root, `%APPDATA%\Nucleic<suffix>`, and its own WSL session, so channels share nothing.
Containers outlive the app, but `nucleic-hostd` runs launch reconcile inline before it starts its sync server
(`NucleicHeadless.swift:217`, then `Hostd.swift:91`), and reconcile removes the shared container left by the previous run. So the
first H2 turn on Windows also creates the shared container fresh. Within one process a stopped container restarts with the volumes it
was created with. After H2 the sessions-area mount among them is constant for the process; the shared spec's other mounts are not
(the project's worktree base when it lies outside `controlBase`, `SessionController.swift:1694-1697`, and the host plugin tree only
when it exists at that moment, `:1710-1712`), an existing limitation H2 neither causes nor fixes.

**Part A's Windows branch** (H2-D9). The root package compiles NucleicCore for Windows (`Package.swift`, `onWindows`), and the
shared container runs there through `WslcContainerEngine`, so H2 applies on Windows: the shared area is mounted instead of the
root. Part A implements the same tables with Foundation path calls under `#if os(Windows)`: kinds from
`FileManager.attributesOfItem` (`.typeSymbolicLink` for links, `.typeDirectory`), creation with
`createDirectory(withIntermediateDirectories: false)`, the no-replace rename with `FileManager.moveItem` (which fails when the
destination exists), the marker through `SessionFileOpen`'s Windows branch (its kind checked before `removeEntry`, which is recursive
there), the marker signature exactly as on POSIX, removal and set-aside with `FileManager.removeItem` and `moveItem`, no `fsync`, and
identity from `.systemFileNumber` (HS6's and HS8's comparisons are skipped when that is zero, and the row is then chosen as for an
equal identity, as before; a sibling's swap in the window between the rename and the second marker write is then not caught on
Windows). Because `moveItem` across volumes silently becomes a recursive copy and a removal, the branch compares the
volumes of the source's and the destination's parent directories (`URLResourceValues.volumeIdentifier`; when that is unavailable, the
drive prefix) before every `moveItem`, and refuses `.otherVolume` when they differ.

What the branch guarantees, and what it does not. The **session directory** is host-only on Windows after H2 too, so the marker, the
older copies and preliminary steps 1 to 6 are as safe as on POSIX apart from the system-call windows. The **shared area is not**: on
Windows it is writable by the WSL shared container, exactly as on a Mac. The branch's set-aside and removal there are path-based
calls, and `FileManager.removeItem` is recursive by path: a sibling that swaps a subdirectory for a link or junction between the
listing and the descent could make the host remove or move files outside the shared area (the first critic's removal race, its S2,
which a revision of this document dropped without saying so). Whether Foundation on Windows descends into a reparse point it meets
during `removeItem` is unverified. So on Windows H2 guarantees provenance (no planted home is adopted, nothing forged decides) and
the narrowed mount, but **not** removal or set-aside that a racing WSL sibling cannot redirect. That residual is open point 13, taken
by the rest of H1, whose helper type needs a Windows branch over handles anyway. The branch is path-based because no Windows compile
or test leg for NucleicCore exists in this environment to check native calls against (`GetFileAttributesW`, `RemoveDirectoryW`,
`DeleteFileW`), and H1-0 and E1 use path-based Windows branches for the same reason; these reasons are stated in the file. Every POSIX
call sits inside `#if !os(Windows)`. The state-table tests are written without platform conditions, so they run on Windows once a
Windows test leg exists.

**Linux.** Linux hosts start no containers, so H2's code runs there only in tests. The no-replace rename on Linux is an `fstatat`
absence check followed by `renameat` (H2-D10), the same fallback macOS uses on volumes without `RENAME_EXCL` and safe for the same
reason (section 3.3.3, move step 2); `renameat2` is not reliably importable from Swift's Glibc module. The fault point
`beforeHomeRename` comes before the absence check, so a test that plants a directory there is seen by the check on every platform.
The Linux test leg checks the tables and the fallback, not a real race.

There is no spec-drift tripwire in H2: the earlier part E was cut (H2-D33).

#### 3.3.10 Archives, transfers, relocation, orphans

- **Archives.** Format unchanged. An archive made before H2 restores into the session directory as today, and the first turn moves
  its home. An archive made after a move holds the marker and no home; the shared home stays live in the shared area. Compression of
  the session directory never includes the shared home. Older copies (`.home-superseded-*`) are archived under the same exclusion
  list as `claude-home/` from landing 2 on (H2-D23); until then they are archived in full, which matters only to users who turned
  compression on (it is off by default).
- **Transfers and resuscitation** keep writing arriving Claude native transcripts into `<root>/<id>/claude-home/projects/…` by path
  (H2-D5). After H2 no container sees that location. The first turn moves the home into the shared area (HS1). Codex rollouts are
  carried by neither. Undo and transfer-out before the first turn find the native file through `existingHomes`.
- **Relocation** copies or renames the whole sessions root, shared area included; containers are stopped first
  (`quiesceForStorageRelocation`).
- **Orphans.** Until landing 2, shared homes with no chat (an older build's `deleteSession` leaves them, since it knows only the
  session directory) are not reported or removed. Landing 2 reports them; nothing moves them automatically.

#### 3.3.11 Homes that record their own path

The fact-finding pass of 2026-11-15 and step 0 of 2026-11-16 checked this on the owner's Mac (file names only; no login file
opened).

**Which versions run.** The agent CLIs are **not pinned**. Every shared container uses `ProjectSandbox.defaultImage`,
`ghcr.io/blakeslee-research/hydrangeaos-agent:26.07` (`Project.swift:131`; `SessionController.swift:1736`); per-session containers use
the project's `sandbox.resolvedImage` (`:1755`). The image's definition (`hydrangea/os/images/agent/Dockerfile:199-216`) installs
`@anthropic-ai/claude-code@latest` and `@openai/codex@latest` from npm and Grok from an unversioned install script, and the legacy
`containers/nucleic-sandbox/Dockerfile` does the same; the image's manifest (`/etc/hydrangeaos/manifest.json`) records toolchains but
not the agent CLIs. So a tag holds whatever the latest versions were when it was last built. In addition "Check for updates"
(`ContainerManager.updateAgentCLIs`, `ContainerManager+Product.swift:310-343`) upgrades Codex and Claude Code in place, inside running
shared containers, to the latest versions; it does not touch Grok. The version that runs is therefore known only by asking the
container. In today's image (built 2026-11-09) the versions are Claude Code 2.1.321, Codex 0.167.0 and Grok 1.0.77.

**What was established, and for which version:**
- **Claude** (102 homes sampled on 2026-11-15, 11 more on 2026-11-16, version 2.1.321 for the latter): the home's own path appears only
  in native transcripts (as quoted text; resume is `--resume <sid>`, located at `projects/<cwd dir>/<sid>.jsonl` under
  `CLAUDE_CONFIG_DIR`, and the cwd does not move), in shell snapshots (regenerated each CLI session), in npm debug logs, and in one
  home's plugin indexes. **A plugin installed from inside a home records its install path and goes missing after the move** until it
  is reinstalled (about 1 home in 100).
- **Codex 0.167.0**, from its source at the tag `rust-v0.167.0`: the app resumes by thread id only (`thread/resume` with `threadId`
  and no path, `hydrangea/Plugins/HydrangeaPluginCodex/CodexAppServerBackend.swift:648-658`), and the app does not set `CODEX_HOME`,
  so Codex's root is `$HOME/.codex` and follows the home. On resume Codex uses the rollout path stored in its state database only when
  that file exists; otherwise it logs `stale_db_path`, finds the rollout by its file name under `$CODEX_HOME/sessions`, and rewrites
  the database row (`thread-store/src/local/thread_rollout_resolver.rs:73-119`, `rollout/src/list.rs:1263-1425`). Of the files that
  name the home's path (in 10 recent Codex homes: the state database's write-ahead log, rollouts, the log databases, a shell snapshot),
  only that row is consulted on resume, and it repairs itself; rollouts hold the path as quoted text only. The app's own stored rollout
  path is rewritten on the move (part B) and refreshed by the next turn.
- **Grok 1.0.77:** no home on that Mac holds `.grok`; its source is not public, and neither its help text nor its binary says whether
  its session store records absolute paths. The app resumes Grok by session id (`--resume <id>`,
  `HydrangeaPluginGrok/GrokCommandLine.swift:29-30`). **Not established.**
- **The ACP agents** get the same home (`HOME` and `CLAUDE_CONFIG_DIR`) when they support containerized runs
  (`SessionController.swift:1444-1446`). **Not established.**
- No home holds a symbolic link into itself (the three links found are Codex's runtime shims under `.codex/tmp/arg0-linux/`, pointing
  outside the home).

**What a later version could change.** A Codex release after 0.167.0 could drop or alter the stale-path fallback, start resuming by
a stored path, or move its root (a `CODEX_HOME` default of its own); a Claude Code release could start recording absolute paths in
its settings or session index. Any of these would make a moved chat start a new native session. Nothing in the image prevents such a
release from arriving, since the tags are rebuilt with `@latest` and "Check for updates" upgrades running containers.

**The checks that follow the version** (H2-D53):
- **At build time** (part of landing 1's integration, by the builder, read-only, about 0.25 hour): record `codex --version` and
  `claude --version` in the image the build will use. If Codex is newer than 0.167.0, re-read `thread_rollout_resolver.rs` and the
  file-name search at that version's tag and record whether the fallback and the repair are still there.
- **On a real Mac**, drills H2-O11a to H2-O11d (section 3.7.3), one per agent: note the installed version inside the shared control
  container before installing H2, move a chat, and resume it.

**Design:** nothing inside a home is rewritten; the home keeps the same host and guest path after the move.

**If a tool turns out to break after a move** (a later Codex, Grok, an ACP agent, or a Claude plugin): the cost is that chat's agent
memory, once. Its home and every file in it are kept at the new path, its canonical transcript is untouched, and the next turn starts
a new native session there. If the build-time check or a drill shows a tool breaking, landing 1 does not ship beyond the channel it
was drilled on until the supervisor has decided, for that tool, between (a) shipping with a release note naming the tool, (b) pinning
a version of that tool in the image whose behaviour was checked, and (c) for Codex, having part B rewrite the rollout path in its
state database (not designed here). The move itself is not made optional per backend; that would be a change to table HS. The earlier
rule ("if the image's Codex lacks the fallback, landing 1 stops") is replaced by this one, because step 0 found the fallback in the
version installed today and no version is fixed.

#### 3.3.12 Log lines

A closed vocabulary. `<tag>` is the session id's first 8 characters. No line holds a path, a file's content or a credential.
- `Session home <tag>: moved into the shared area`
- `Session home <tag>: created in the shared area` / `Session home <tag>: created in the session directory`
- `Session home <tag>: completed an interrupted move`
- `Session home <tag>: the home recorded in the shared area was gone; made a fresh one`
- `Session home <tag>: an older copy became the home again`
- `Session home <tag>: <SessionHomeSetAside raw value>`, among them
  `Session home <tag>: removed a home record that no Nucleic build wrote`
- `Session home <tag>: <HomeRefusal raw value>; turn not started`
- `Session storage: the home record key cannot be read or created; control chats will not start` (once per process, at launch)
- `Session home <tag>: ignored a reported native transcript outside the home`
- `Session storage <tag>: removed <n> homes from the shared area`
- `Session storage <tag>: a home removal stopped; left for the next sweep`
- `Container mounts <tag>: <ContainerMountRefusal raw value>; turn not started`
- H2-G0 (section 3.3.15) adds no log line: a refused turn ends with `DataRootReadOnlyError`'s text in the chat, as a refused send does
  today.
- Landing 2: `Session storage: <n> homes in the shared area have no chat; <m> set-aside copies` and
  `Session homes: prepared <n> chats for an older build`
- Part K, written only when the scan renamed an entry or did not finish (a scan that finds nothing writes no line; its record file is
  the evidence). `<tags>` are the first 8 characters of up to 20 session ids, then `and <k> more`:
  `Session storage: renamed aside <n> entries named like a session that were links or not directories (examined <m> entries): <tags>`
  and `Session storage: the link scan of the sessions root did not finish (<SessionRootLinkScan.Incomplete raw value>); it runs again at the next launch`

#### 3.3.13 The format bump (the owner's answer to H2-Q1, 2026-11-16: "Bump in landing 1", kept on 2026-11-16 when asked again)

**What changes.** Part K sets `DataRootFormatVersion.currentVersion` from 1 to 2, in `Sources/NucleicCore/DataRootFormatVersion.swift`,
replacing the declaration and its doc comment (`:24-29`) with:
```swift
    /// This build's on-disk format version. 1 is the first stamped format; 2 (session storage
    /// hardening, H2) changes no record. It was bumped for SECURITY: a build that knows only
    /// version 1 opens this data root read-only: an older channel on the same Mac then refuses
    /// new messages and chats there, and one that carries H2-G0 starts no turn at all, so none
    /// of its containers can mount the whole sessions root. Older builds without H2-G0 still
    /// start some automatic turns (session storage hardening plan, section 3.3.13).
    ///
    /// **Bump this whenever the on-disk transcript / database / archive format gains records or
    /// columns an older reader cannot understand** (a new `AgentEvent` kind, a new migration, a
    /// new archive layout). Forgetting to bump is the failure this guard exists to prevent.
    public static let currentVersion = 2
```
Nothing else in the file changes. The mechanism is the guard that exists: at the first launch of an H2 build on a data root,
`resolve(markerURL:…)` finds `format-version.json` absent, corrupt or lower and stamps version 2 with that build's description;
every later launch of an H2 build finds it equal and leaves it alone. A build whose `currentVersion` is 1 and that has the guard
(2026-10-26 on) finds version 2 above its own and returns `.readOnly(version: 2, writtenBy: <the H2 build>)`. It never lowers the
marker. `nucleicd` and `nucleic-hostd` reach the same verdict through `NucleicHeadless.makeStore` (`Nucleicd.swift:78`,
`Hostd.swift:68`); no iOS code and no wire type reads the marker.

**What the bump does in a build that already exists** (step 0, read at the tip `f21ac7ec7`; the shipped builds' own code was not
read, but the guard's first commit, `d060751ca` of 2026-10-26, has the same design). With a `.readOnly` verdict the app and the
headless hosts open the database read-only (`NucleicApp.swift:89-92`, `NucleicHeadless.swift:82-85`, `GRDBMetadataStore(readOnly:)`),
show the notice, and:
- **refuse**, through `requireWritable()`, `AppStore.sendToSession` (`AppStore.swift:8968`), `createSession` (`:14992`, `:15110`),
  `sendToOpenSession` (`:16827`) and `sendInput(_:_:)` (`:30966`): the popup composer's send, a new chat, the open chat's send, and
  the send that arrives over the wire;
- **skip** the sidecar preparation (`:6227`), auto-archive (`:18539`), the storage sweeps (`:19304`, `:19399`, `:19504`, `:19577`,
  `:19668`), R1 (`AppStore+SessionPathRepair.swift:103`), the orphan inventory, the integrity scan, the archiver
  (`SessionStorageArchiver.swift:903`, `+Transaction.swift:275`), the relocator (`StorageRelocator.swift:177`) and knowledge writes;
- give each reconstructed controller a transcript writer whose writes throw (`reconstructController`, `:6249-6254`).

**What it does not stop.** `SessionController` itself never checks the verdict: `start(prompt:)` (`SessionController.swift:2522`),
`resume()` (`:2599`), `sendInput` (`:2700`) and `resumeAfterHandoff(at:)` (`:4080`) go on to `prepareTurn`, `containerSpec` and the
backend, and a failed transcript append is swallowed (`SessionController.ingest`, `:4317-4321`, "degrade: keep the provisional
event"). These callers reach existing chats' controllers without the check (each named by the function that contains the call):

| Entry point | Where | Reaches | Reachable on a read-only root? |
|---|---|---|---|
| Orchestra supervisor recovery | `briefOrchestraSupervisorOnRestart` (`AppStore.swift:5254`), from `recoverInterruptedOrchestraSupervisors`: inline in `loadSessions` for `nucleicd` and `nucleic-hostd` (`:5110`), in the app's deferred maintenance | `sendInput` | **yes, at launch, with no user action** |
| Orchestra workers | `runOrchestraWorker` (`:16130`), `runReboundOrchestraWorker` (`:16212`), `runBlockingWorker` (`:16306`) | `start`, `sendInput` | a new worker needs `createSession`, which refuses; a rebound worker reuses an existing chat |
| A tool's UI event | `ingestUI` (`:20316`) | `sendInput` | only during a turn |
| Context switch | `performContextSwitch` (`:22074`) | `sendInput` | yes, by a user action |
| Project misroute | `resumeAfterProjectMisroute` (`:22498`) | `sendInput` | yes, by a user action on the alert |
| Turn disposition | `classifyDisposition` (`:22820`) | `sendInput` | only after a turn |
| Standby prewarm | `prepareStandbyBackend` (`:29370`) | `preparedPrewarmRunSpec` → `containerSpec` | yes, when the mesh asks this Mac to stand by |
| Monitor events | `monitorEventSink(for:)` (`:33331`) | `sendInput` | yes, when a watch fires |
| Mesh messages | `deliverMeshMessages` (`:33502`) | `sendInput` | **yes, when another device or agent messages a chat** |
| Model choice | `activateChatAwaitingModelSelection` (`:34115`) | `sendInput` | yes, by a user action |
| Obsidian events | `obsidianEventSink(for:)` (`:34278`) | `sendInput` | yes, when the vault changes |
| Step handoff | `pauseForHandoff` (`AppStore+Transfer.swift:57`), `continueAfterHandoff` (`:88`), `rerunResuscitatedStep` (`AppStore+HydrangeaNode.swift:3071`) | `resumeAfterHandoff(at:)` | yes, from the mesh |
| Lock-wait recovery (a caller this table missed; found by H2-G0's review) | `LockWaitRecoveryMonitor.finish` (`LockWaitRecoveryMonitor.swift:65`; the send is at `:92`) | `sendInputAfterCurrentRun`, then `sendInput` | yes, when an arbitration ends |

So a guard-aware build without H2-G0, on a version-2 root, refuses what the user types but still starts turns at launch (an
interrupted Orchestra run), on events (Monitor, Obsidian, mesh messages, standby requests) and on some user actions. Each such turn
of a control chat runs in that build's shared container, which mounts the whole sessions root. What the turn does to worktrees
happens; what it says is not saved, since the transcript writes are refused and the refusal is swallowed. Which shipped Beta, RC and
Stable builds contain the guard is not established: the guard is in `dev` and `canary`, and not in `main`.

**What H2-G0 changes.** H2-G0 (section 3.3.15) puts one verdict check where every turn start and every prewarm passes. A build that
carries it starts no turn and no container on a root a newer build stamped. It is **built and committed** (`48790c6b7`, 2026-11-16;
section 3.3.15 describes it as built), so every build cut from that commit on carries it and, on a root a newer build stamped,
starts no turn, no backend process and no container; for those, "starts no turn and no container" is true. A build that exists
today does not carry it, and nothing can change that. It was built first so that the builds a user still runs when H2 ships are, as
far as possible, ones cut from that commit on.

**The test that proves an older reader goes read-only** (part K, appended to `Tests/NucleicCoreTests/DataRootFormatVersionTests.swift`
in that file's XCTest style): `testABuildThatKnowsOnlyVersionOneOpensAnH2RootReadOnly` stamps a marker with
`resolve(markerURL:currentVersion: DataRootFormatVersion.currentVersion, build: "H2 (1)")`, asserts the marker holds version 2, then
calls `resolve(markerURL:currentVersion: 1, build: "older (1)")` and asserts `.readOnly(version: 2, writtenBy: "H2 (1)")`, the notice
text, that `requireWritable()` throws `DataRootReadOnlyError`, and that the marker's bytes are unchanged. A second case,
`testTheFormatVersionIsTwo`, pins `DataRootFormatVersion.currentVersion == 2`, so that undoing the bump is a deliberate edit of a
test and not a silent one. The consumer side (the store opens read-only, knowledge writes refuse, restores refuse) is already proved
by `DataRootReadOnlyModeTests` against a marker of 999 and is unchanged. These tests prove the verdict; that a read-only build starts
no turn is H2-G0's to prove (section 3.3.15). Three test files name `DataRootFormatVersion`, and none assumes the value 1 (step 0,
2026-11-16): `DataRootFormatVersionTests.swift` passes `currentVersion:` explicitly (`:41-55`); `DataRootReadOnlyModeTests.swift`
compares with `currentVersion` (`:68`) and stamps 999 elsewhere; and R1's `SessionTranscriptPathRepairTests.swift:780` stamps
`currentVersion + 1` to show that the repair is skipped in a read-only root. All three stay valid at version 2 and are re-run by part
K with no edit; the builder greps `Tests` again at dispatch.

**What stays exposed, stated truthfully.**
- A build **already running** when H2 first launches on the Mac keeps running turns with its whole-root mount until it quits: the
  verdict is read once per process (`verdict(forDataRoot:)` caches it in `launchVerdicts`), and the marker is never read again.
- A build **older than the guard** (before 2026-10-26) does not read the marker at all and runs fully. `main` does not contain the
  guard.
- A build **that has the guard but not H2-G0**, launched after the bump, still starts the turns of the table above, each in its
  whole-root shared container, and loses what those turns say.
- **Windows and Linux** are not affected by the bump's purpose: Windows channels have a data root each (an older build of the same
  channel is the only one that shares it), and Linux starts no containers.
- State planted before the bump (section 3.3.9) is not undone by it.

**Cost.** Every older channel on that Mac that has the guard (RC, Beta, Canary, an older dev build; Stable only if it has the guard)
stays read-only until it ships H2, and no later build can undo the bump without the user editing `format-version.json` (an
unsupported step that reopens the exposure; drill H2-O8 uses it on purpose). In such a channel without H2-G0, a turn its unchecked
paths start does its work but leaves no record in the chat (above): a cost the owner was not told when first answering H2-Q1 on
2026-11-16, and was told when asked again the same day (section 5, item 5). The users able to run several channels at once are the
ones able to update them.

**Release notes.** The entry for the release that carries H2 must say, in these terms (the supervisor fills the two version
placeholders): "After this version starts for the first time on a Mac, older Nucleic versions on that Mac (Stable, RC, Beta, Canary,
or a developer build) can no longer change your chats until they are updated: they show your chats and refuse new messages and new
chats. Versions from <the first release with H2-G0> on start nothing at all in that state. Versions before it can still start a turn
on their own in an existing chat, when they resume an interrupted Orchestra run or when a Monitor, an Obsidian watch or a message from
another device wakes a chat; such a turn is not protected and what it says is not saved, so quit those versions and update them.
Versions from before <the first release with the read-only guard> ignore this change entirely. A Nucleic that is already running
when this version first starts stays unprotected until you quit it. Going back to an older Nucleic without updating it requires
editing `format-version.json` by hand and is not supported." The supervisor writes it before the release; no build contains it.

**Timing.** The bump is part K's one-line change in landing 1 and ships with the layout change; no build that carries it may be
released without parts A to D, because the bump promises that the exposure is closed for builds launched afterwards. H2-G0 shipped
earlier, on its own: it is built and committed as `48790c6b7` (section 3.3.15), though no release contains it yet. (A developer Mac that runs an intermediate build from the worktree
stamps 2 on its own data root, which is the intended effect there too.)

**The drill** is H2-O14 (section 3.7.3), which also records what an older build without H2-G0 does with an interrupted Orchestra run.

#### 3.3.14 The one-time scan of the sessions root (the owner's answer to H2-Q7, 2026-11-16: "Scan for linked folders")

**Why.** Before H2 every shared-container agent could write the whole sessions root, and an older build still running at H2's first
launch still can. A session directory `<root>/<id>` replaced by a symbolic link (or another non-directory) is not undone by H2's
turn setup: E1 refuses every turn of that chat with `.sessionDirectory`, for good, and hydration and appends go through the parent
(section 3.3.9). The scan renames such entries aside once, so that they are no longer at a name the host uses.

**Which part owns it: part K** (the data-root part), a new file `Sources/NucleicCore/SessionRootLinkScan.swift` and its tests, with
the call itself a single line in part D's `AppStore.swift` region (H2-D43). Reasons: (1) the scan is a function of two directories
and the format verdict and needs no layout type, so it does not wait for part A, whose 5.0 days gate B, C, D, F and G; (2) a new file
and a new test file overlap no region of parts A to G, and the one call belongs to part D, the landing's only `AppStore.swift`
writer; (3) the bump of section 3.3.13 and the scan are both "first launch on a data root" facts that live beside
`format-version.json`, so one part owns the data-root files and their tests.

**When it runs.** Once per data root, at the first launch of an H2 build on a writable data root, in
`AppStore.loadSessions(deferringStartupMaintenance:)`, directly before the call `await repairRelocatedSessionTranscriptPaths()` (R1,
`AppStore.swift:4929`), off the main actor and awaited; that is the third step of `loadSessions`, after `loadHydrangeaMirrors` and
`rehydratePendingHydrangea`, which read no session row (step 0 checked this). It runs before R1 because R1 decides that a session "exists at the current
root" by probing `<root>/<id>/<file>`, and that probe passes through a link at `<root>/<id>`: without the scan R1 could rebase a row
onto a planted link. It also runs before any row is hydrated, before any `ensureController` and before the integrity scan. The
headless host reaches it through the same `loadSessions`. It does nothing when `dataRootVerdict.isReadOnly` (a newer build's root is
never written) and writes no record then, so it runs at the first writable launch. It looks only at the registered sessions root
(`storageLocations.sessions`); rows that name another root are not examined.

**The rule.** `SessionRootLinkScan.runIfNeeded(sessionsRoot:dataRoot:verdict:…)`, POSIX:
1. *Done already?* `SessionFileOpen.readRegularFile(<data root>/sessions-link-scan-v1.json, limit: 4096)` decodes to a `Record`
   whose `version` is 1: return `.alreadyDone`, having read one file. Anything else (absent, a link, a directory, unparseable, another
   version) means the scan has not completed.
2. *Open the root.* `open(root, O_RDONLY|O_DIRECTORY|O_CLOEXEC)`. A sessions root reached through a link is accepted, as the work
   directory accepts it; the root is the user's setting, not an entry an agent names. `ENOENT` or `ENOTDIR`: return `.noSessionsRoot`,
   create nothing, write no record, log nothing; the scan runs when the root exists. Another failure: `.incomplete(.rootUnreadable)`.
3. *List* the names through `fdopendir(dup(fd))` and `readdir`, skipping `.` and `..`. Nothing else is listed or opened.
4. *Named like a session id* means exactly a string that `UUID(uuidString:)` accepts (the hyphenated 36-character form either case,
   as `SessionID.generate()` and `SessionStorageArchiver.sessionID(forStorageEntry:)` use), with no leading dot and no suffix. So
   `<id>.tar.gz`, `<id>.x`, every dot-name (`.quarantine`, `.control-homes`, `.integrity-scan-v1.json`, the archiver's transient names)
   and every other name are never examined, and neither is a link at any of them.
5. *Judge the kind* with `fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW)`. A directory is left alone, whoever owns it and whatever it
   holds (E1's check handles those). A link, a regular file, a FIFO, a socket or a device is flagged. `ENOENT` (the entry vanished
   since the listing) is skipped; another failure is `.incomplete(.entryUnreadable)`.
6. *Rename a flagged entry* to `.not-a-session-<name as listed>-<UTC ms>-<8 hex>` in the same directory, with `renameat(fd, name, fd,
   newName)`, after `fstatat` of `newName` found it absent (ENOENT); an occupied name retries once with a new suffix, `now` and
   `randomSuffix` injected as in the layout. `renameat` moves the entry itself: a link is renamed as a link and a FIFO is renamed
   without being opened. **Nothing is opened, read, listed or `stat`ed through a flagged entry, and its target is never touched.**
   `ENOENT` at the rename (another process did it first) counts as done; any other errno is `.incomplete(.renameFailed)`. The new
   name starts with a dot, ends in eight hex digits (never one of the archiver's transient suffixes) and is not `.control-homes` or
   `.quarantine`, so `SessionStorageArchiver.sessionID(forStorageEntry:)` returns nil for it and the archiver's reconcile, the
   integrity scan, the orphan inventory and landing 2's report ignore it.
7. *Record last.* After the pass, when at least one rename happened, `fsync` the root's descriptor. Then, only when every listed
   entry was examined and every flagged entry renamed, write `<data root>/sessions-link-scan-v1.json`: a regular file, mode 0600,
   `{"completedAt":"<ISO 8601>","examined":<entries listed>,"renamed":<entries renamed>,"version":1}` with sorted keys, through
   `SessionFileOpen.writeNewFile(_:contents:mode: 0o600)` (an exclusive temporary file, then a rename). A failed write is
   `.incomplete(.recordNotWritten)`.
8. *Log.* One line, section 3.3.12, when something was renamed or the scan did not finish; otherwise none.

On Windows the same rule runs over Foundation path calls (`attributesOfItem` for the kind, `moveItem`, which fails when the
destination exists), path-based and not race-free, read and not compiled (open points 4 and 5), under `#if os(Windows)`.

**If the scan is interrupted.** A quit, a crash, a failing listing, `fstatat` or rename, or a record that cannot be written leaves no
record. Nothing is rolled back: a rename is the whole change for its entry, so a renamed entry stays renamed and no longer matches the
rule. The next launch runs the scan from the top and does the remaining work only. A scan that cannot finish (a permission error on
one entry, say) therefore repeats at every launch, costing one listing and logging its "did not finish" line each time, until it
completes (H2-D45).

**Once per data root and never again.** After the record is written no launch lists the root for this purpose: the later cost is one
file read at a mid-run `loadSessions`. The record lives in the data root, which every channel of that Mac shares, so a second H2
channel skips; a Chat Storage relocation does not reset it, and an entry planted in a relocated root after the scan is not examined.
Nucleic never deletes the record; deleting it by hand runs the scan again. Two processes starting at once may both scan: the loser's
rename meets `ENOENT` and counts as done, and both write the same record.

**What the user sees for that chat afterwards.** The row stays in the database and nothing is deleted. The entry is gone from the
chat's name, so the chat has no storage: the sidebar lists it at launch, and it drops out of the list when clicked, or at launch for
a chat that was running when the app last quit; opening it shows nothing, and a message sent to it is dropped without a message. This
is what every chat with a missing transcript does today (hydration skips a missing file, section 3.2.3); the app tells the user nothing in the
interface, and only the log line (with the chat's 8-character tag) says why. Before the scan the same chat refused every turn with
`.sessionDirectory`; the scan trades a refused chat for a missing one, as the owner chose. If the real directory still exists under
another name (a planted swap leaves it as `<id>.x` or similar), the user recovers it by hand: quit, rename it back to `<root>/<id>`,
relaunch. Nothing in the scan does this, because nothing can tell a real directory from a planted one by its name.
Planted hooks, settings entries and `CLAUDE.md` in per-session homes stay, as section 3.3.9 documents.

**What the integrity scan then reports.** For a chat with at least one event (`lastSeq > 0`), the integrity scan after the first
window paint finds no transcript, no archive and no directory at `<root>/<id>`, writes `<root>/.quarantine/<id>.json` with the reason
`noStorage: neither a directory nor an archive`, logs `Session storage: quarantined <id> — noStorage: …`, and keeps automatic
maintenance off that chat (`storageQuarantinedSessions`). Because Nucleic never removes a quarantine record ("lifting one is an owner
action"), a chat whose real directory the user later renames back stays quarantined until the user deletes `<root>/.quarantine/<id>.json`.
A chat with no event is not checked and reports nothing. The renamed entry itself is reported by no scan: the orphan inventory and
the integrity scan ignore dot-names. It stays in the root until the user removes it; the relocator copies it with the rest of the
root, as it copied the entry under its old name.

**Tests** (part K, `Tests/NucleicCoreTests/SessionRootLinkScanTests.swift`, Swift Testing; each builds a temporary data root and
sessions root with a sentinel directory `outside/` beside them whose bytes, modes and entries must be identical afterwards; `now`
and `randomSuffix` are injected, and a watchdog fails any test whose call does not return in 10 seconds):
- `aLinkNamedLikeASessionIsRenamedAndItsTargetIsUntouched`: a link to `outside/`, a link to a file and a dangling link, each named
  with a session id; each is renamed to the exact `.not-a-session-…` name, is still a link, and `outside/` is unchanged. Proves the
  rename acts on the entry and never follows it.
- `aFifoAndAFileNamedLikeASessionAreRenamedWithoutBeingOpened`: a FIFO made with `mkfifo`, a regular file and a Unix socket; each
  renamed, none opened (the FIFO has no reader or writer attached afterwards). Proves the scan cannot block on a special file.
- `directoriesAndEveryOtherNameAreLeftAlone`: real session directories (one empty, one holding a transcript), `<id>.tar.gz`, `<id>.x`,
  a link at `<id>.x`, a link at a non-UUID name, `.quarantine`, `.control-homes`, `.integrity-scan-v1.json`, an archiver transient
  name, and an upper- and a lower-case id directory; all untouched. Proves the rule's "exactly a session id, not a directory".
- `theRecordIsWrittenLastAndTheScanRunsOnlyOnce`: the first call returns `.completed` with the counts, and the record holds them (mode
  0600, sorted keys, version 1); a link planted afterwards and a second call give `.alreadyDone` and the link is still in place.
  Proves "once per data root and never again".
- `anInterruptedScanWritesNoRecordAndTheNextRunFinishes`: for each fault point (`beforeListing`, `beforeRename`, `afterRename`,
  `beforeRecord`) a thrown non-errno error stops the run; no record exists, nothing outside changed; a second run without faults
  renames what remains, never renames a renamed entry again, and writes the record.
- `aFailedRenameLeavesNoRecordAndTheScanRepeats`: an injected `EACCES` at `beforeRename` gives `.incomplete(.renameFailed)`, no record;
  the next run without the fault completes. Also `aFailedListingGivesRootUnreadable` and `aFailedRecordWriteGivesRecordNotWritten`.
- `aMissingSessionsRootIsNotCreatedAndNotRecorded`: no directory is created, no record is written, no log line; a file at the root's
  name gives the same.
- `aReadOnlyDataRootIsNeitherScannedNorRecorded`: with a `.readOnly` verdict a planted link stays and no record exists.
- `aSessionsRootReachedThroughALinkIsScanned`: the root itself is a link to a directory holding a planted link; the entry is renamed.
- `theNewNameIsIgnoredByEveryEnumerator`: `SessionStorageArchiver.sessionID(forStorageEntry:)` returns nil for it, and
  `SessionStorageArchiver.reconcileSessionsRoot`, the orphan inventory scan and `SessionStorageIntegrityScanner.run` leave it
  and report no orphan for it.
- `afterTheScanTheChatIsReportedAsHavingNoStorage`: a session row with `lastSeq > 0` whose directory was a link; after the scan
  `SessionStorageIntegrityScanner.check` writes `.quarantine/<id>.json` with `noStorage`; a chat with `lastSeq == 0` is not reported.
  Documents what the user sees.
- `twoScansAtOnceRenameEachEntryOnce` (two threads, synchronised at `beforeRename`): every flagged entry is renamed exactly once,
  the other thread counts it as done, and one valid record results.
- `theLogLineHoldsCountsAndTagsOnly`: the line matches section 3.3.12, names no path, lists at most 20 tags and then `and <k> more`;
  a scan that finds nothing writes none.
- In part D's `AppStoreSessionHomeTests.swift`: `theLinkScanRunsOnceBeforeSessionRowsAreRead` (an `AppStore` over a temporary data
  root; `loadSessions()` renames a planted link before the row is hydrated and before R1's repair, a second `loadSessions()` after a
  new plant leaves it, and a read-only verdict skips it).

**The drill** is H2-O15 (section 3.7.3). **The size** is in section 3.10.

#### 3.3.15 H2-G0: a newer data-root format stops every turn (before H2, on its own; as built)

**Status 2026-11-16: COMMITTED, drill not yet run.** Built on its own, ahead of H2, as `48790c6b7` ("H2-G0: on a read-only data root
no turn, backend or container starts") on `nucleic/tidy-coral-lynx-jkxd`, dated 2026-11-16: 3 files, 779 lines added and 4 removed
(`Sources/NucleicCore/SessionController.swift` 55 lines changed, `Sources/NucleicCore/AppStore.swift` 4 lines added, and the new
`Tests/NucleicCoreTests/ReadOnlyTurnGateTests.swift`, 724 lines). Two reviews read it: one of the change, which found that the
standby prewarm was not gated (subsection 3.3.15.1), and one of the fix, which found it sound. The text below up to the size
paragraph is the plan, corrected to what was built where the two differ; subsections 3.3.15.1 to 3.3.15.6 are the built state
against the plan, and the drill closes the section. Function names are the authority; `SessionController.swift` line numbers are
those of `48790c6b7`.

**What and why.** Section 3.3.13 shows that a read-only verdict refuses only the entry points that check it, and that at least four
paths reach an existing chat's controller without the check. H2-G0 makes every build cut from the day it lands honour a newer format
completely: such a build, on a data root that a newer build stamped, starts no turn and no container, by any path. It cannot change
builds that already exist. It is **independent of H2's parts** (it needs no layout type, no guard and no marker), and of H3; it was built
on its own, **before H2, and committed as `48790c6b7` on 2026-11-16**, so that the builds people still run when H2 ships carry it (H2-D48).

**The choke point.** `SessionController.preparedContainerSpec()` (`SessionController.swift:1869-1892` at `f21ac7ec7`). Every turn start
passes through it, host runs included (it returns `.host` for them): `start(prompt:)` (`:2522`, via `prepareTurn` at `:2543`), `resume()`
(`:2599`, `:2608`), `startConversationalTurn` (`:2804`, `:2811`; reached from `sendInput`'s conversational branch at `:2731` and from
`finishRun`'s queue flush at `:4600`), and `resumeAfterHandoff(at:)` (`:4080`, `:4103`) all call `prepareTurn` (`:2458`), which first
merges the parent branch after an autoshipped turn (`syncParentBeforeRestart`, `:2460`, a Git write in the worktree) and then calls
`preparedContainerSpec()` (`:2461`). So G0 checks in two places on this path: as the first statement inside `prepareTurn`'s task,
so that the merge does not run either, and as the first statement of `preparedContainerSpec()`, which the prewarm reaches without
`prepareTurn`. The only container start without a turn, the prewarm (`preparedPrewarmRunSpec`,
`:2490`, which `AppStore.prepareStandbyBackend` calls), calls it too (`:2492`). Every caller already handles its `.refused` result
before building a spec or starting anything: the turn ends with `refusedTurnStream()` and the prewarm returns nil. (For the prewarm
the controller's check alone is not enough: it answers "writable" for the prewarm's temporary transcript, so the store carries the
same refusal at the top of `AppStore.prepareStandbyBackend`; subsection 3.3.15.2.) The container
itself is started later, by the backend from the `RunSpec`'s container (`ContainerControlPlane`, `ContainerManager.ensureRunning`) or by
the MCP preflight (`preflightContainerMCP`, `:1951-1958`), both of which only `prepareTurn`'s `.ready` result reaches.

**The one entry point that needs its own line.** `SessionController.sendInput(_:display:echoToTranscript:)` (`:2700-2744`): in a chat
that is not conversational, it hands the input to the running backend process with `backend.send` (`:2739`) and prepares nothing. No
backend process can exist in a read-only build that carries G0 (starting one needs the choke point), so this line is a second lock,
not the first; it also keeps the input out of the queue.

**What the check is** (frozen; it compiles against `f21ac7ec7`, where `DataRootReadOnlyError`'s memberwise initializer is internal to
NucleicCore and `session.transcriptPath` is a `String`):
```swift
    /// H2-G0: a newer build advanced the data root that holds this session's storage. Uses the
    /// verdict `AppStore.init` registered for the registered sessions root (else the marker of the
    /// transcript's grandparent, read once per process), so it costs a lock and a lookup per turn.
    private func readOnlyDataRootRefusal() -> DataRootReadOnlyError? {
        let directory = URL(fileURLWithPath: session.transcriptPath).deletingLastPathComponent()
        guard case .readOnly(let version, let build) =
            DataRootFormatVersion.verdict(forSessionDirectory: directory) else { return nil }
        return DataRootReadOnlyError(foundVersion: version, writtenBy: build)
    }

    /// The read-only refusal `prepareTurn` or `preparedContainerSpec()` stored for this turn;
    /// `refusedTurnStream()` prefers it to a home refusal and clears it.
    private var readOnlyRefusalForTurn: DataRootReadOnlyError?

    /// A read-only refusal as a refused turn's error: `consume` records `"\(error)"`, so this
    /// carries `DataRootReadOnlyError`'s own text, the one a refused send shows.
    private struct ReadOnlyTurnRefusal: Error, CustomStringConvertible {
        let refusal: DataRootReadOnlyError
        var description: String { refusal.errorDescription ?? "" }
    }
```
(The third member, the `ReadOnlyTurnRefusal` wrapper, is not in the plan's first text; it was needed because `consume` records
`"\(error)"`, and a bare `DataRootReadOnlyError` would print in its debug form. It is built as shown.)
- In `preparedContainerSpec()`, as its first statement, before `cloudflaredSSHHost()` and `containerSpec`: if
  `readOnlyDataRootRefusal()` returns a refusal, store it in `readOnlyRefusalForTurn` and return `.refused`.
- In `prepareTurn(restartingAfterAutoship:)`, as the first statement inside its task, before `syncParentBeforeRestart`: the same, and
  return `.refused`.
- In `refusedTurnStream()` (`:2095-2099`): finish with `readOnlyRefusalForTurn`, wrapped in `ReadOnlyTurnRefusal`, when it is set (and
  clear it), else as today. A turn that ends this way (a start, a resume, a queue flush) shows `DataRootReadOnlyError`'s text, "This
  data was last written by a newer Nucleic (<build>); this build will not modify it.", as its error event in the live chat, which is
  what a refused send shows today. The event is not saved (the writer refuses), as today. This is true only for those entries: a send
  that `sendInput` throws reaches its caller, and several callers discard the error (subsection 3.3.15.3).
- In `sendInput(_:display:echoToTranscript:)`, directly after the engine-switch guard: if `readOnlyDataRootRefusal()` returns a
  refusal, throw it. Callers that use `try?` drop it, as they drop every other refusal; the chat then shows nothing of the refusal.

The three members are placed directly after `refusedTurnStream()`, outside the regions part B later edits.

**Built beyond this list** (each found while building or by the first review; subsection 3.3.15.1 gives the reasons): a guard at the
top of `AppStore.prepareStandbyBackend`; a line in `refusesCheckpoint` so that a refused step handoff is returned to its caller;
the clearing of `readOnlyRefusalForTurn` in the `.refused` arm of `preparedPrewarmRunSpec()`; and a condition around the Codex and
Grok login read-back in `finishRun`.

**Every entry point, and what covers it** (the AppStore callers of section 3.3.13's table, and the ones that already check):

| Entry point (AppStore unless named) | Reaches | Covered by |
|---|---|---|
| `sendToSession`, `sendToOpenSession`, `sendInput(_:_:)` | `SessionController.sendInput` | their own `requireWritable()` (unchanged), and the choke point |
| `createSession` | no controller is made | its own `requireWritable()` (unchanged) |
| `briefOrchestraSupervisorOnRestart`, `runReboundOrchestraWorker`, `ingestUI`, `performContextSwitch`, `resumeAfterProjectMisroute`, `classifyDisposition`, `monitorEventSink(for:)`, `deliverMeshMessages`, `activateChatAwaitingModelSelection`, `obsidianEventSink(for:)` | `SessionController.sendInput` (or `sendInputAfterCurrentRun`, which calls it) | the choke point (conversational chats), `sendInput`'s own line (others) |
| `runOrchestraWorker`, `runBlockingWorker` | `SessionController.start(prompt:)` | the choke point |
| `pauseForHandoff`, `continueAfterHandoff` (`AppStore+Transfer.swift`), `rerunResuscitatedStep` (`AppStore+HydrangeaNode.swift`) | `SessionController.resumeAfterHandoff(at:)` | the choke point |
| `LockWaitRecoveryMonitor.finish` (`LockWaitRecoveryMonitor.swift`; the plan's table missed it) | `SessionController.sendInputAfterCurrentRun`, then `sendInput` | the choke point (conversational chats), `sendInput`'s own line (others) |
| `ContextSwitchHandover.compose` (`ContextSwitchHandover.swift`; also missed) | `SessionController.beginPrivateTurn`, which calls `sendInput` | the same `sendInput` line |
| `prepareStandbyBackend` | `SessionController.preparedPrewarmRunSpec()` | the store's own guard at the top of `prepareStandbyBackend` **and** the choke point; the controller's check alone does not stop it (subsection 3.3.15.2) |
| Leased runs this Mac serves to a peer (`NucleicBackendLease`) | a lease's own workspace | not a turn of this data root's sessions; outside G0, as outside the mount guard (section 3.3.7) |

**`AppStore.swift`: one guard.** The plan said no edit, on the reasoning that every AppStore path reaches a turn through a
`SessionController` method. That holds for every path but one, and the first review found it: the standby prewarm (subsection
3.3.15.2). H2-G0 adds one statement to `AppStore.swift`, as the first line of `prepareStandbyBackend`, and nothing else. It does not
compete with part D, the landing's single writer of that file, because it lies in a function part D does not edit; part D's author
re-reads the file at dispatch. The existing `requireWritable()` calls stay.

**Tests** (new `Tests/NucleicCoreTests/ReadOnlyTurnGateTests.swift`, Swift Testing; temporary sessions roots, each registered with
`DataRootFormatVersion.registerSessionsRoot(_:verdict:)` under a unique path so parallel tests do not share a verdict; a counting fake
backend and a counting MCP launch resolver; no runtime. The plan also specified a counting fake container manager; none was built,
and subsection 3.3.15.4 says what the tests use instead and what that leaves unproven):
- `everyTurnStartRefusesOnANewerRoot`, parameterised over `start(prompt:)`, `resume()`, a conversational `sendInput`, a
  non-conversational `sendInput`, the queue flush in `finishRun`, `resumeAfterHandoff(at:)`, `preparedPrewarmRunSpec()` and the silent
  send the event sinks make (`sendInputAfterCurrentRun`), with the verdict `.readOnly(version: 999, writtenBy: "newer (1)")`: no
  backend `start`, `resume` or `send` call, no MCP resolution after the refusal, and the turn ends with `DataRootReadOnlyError`'s
  text (a send throws it, a start, a resume and a queue flush record it as the turn's error event, the handoff returns it, the prewarm
  returns nil). This test's prewarm case checks the controller's own gate only (subsection 3.3.15.2).
- `aWritableRootStartsEachExactlyOnce`: the same driver with `.writable`; each entry point reaches the backend once. Proves the gate
  refuses nothing else.
- `theGateIsTheFirstStepOfPreparation` (a source-order test in the style of `SessionControllerTests.swift:497`): in
  `prepareTurn(` the call `readOnlyDataRootRefusal()` comes before `syncParentBeforeRestart(`; in `preparedContainerSpec()` it comes
  before `cloudflaredSSHHost()` and `containerSpec(`; and in `sendInput(` it comes before `backend.send(`.
- `everyBackendCallInTheControllerIsGated` (source enumeration of `SessionController.swift`): the functions whose bodies contain
  `backend.start(`, `backend.resume(` or `backend.send(` are exactly `start(prompt:)`, `resume()`, `startConversationalTurn`,
  `resumeAfterHandoff(at:)` and `sendInput`; each of the first four calls `prepareTurn(` before its backend call; `containerSpec(` is
  called only from `preparedContainerSpec()`, and `preparedContainerSpec()` only from `prepareTurn` and `preparedPrewarmRunSpec`. A new
  function that reaches a backend or builds a spec without passing the gate fails this test, and its author must add it to the list
  deliberately.
- `containerStartsHappenOnlyBehindTheGate` (source enumeration of `Sources/NucleicCore`): the plan said that the files calling a
  container manager's `ensureRunning(` are exactly three; there are **seven**, and the test pins the sixteen call sites, each as a
  file and its enclosing function. `SessionController.swift` (`preflightContainerMCP`, the MCP preflight) and
  `Container/ContainerControlPlane.swift` (`bringUp`, the backend's bring-up from a `RunSpec`'s container) are the two that start a
  session's container behind the gate. `Runtime/NucleicPlatformTools.swift` holds ten of the sixteen, in the agent's own tool handlers
  (the Linux container, Linux VM, macOS VM, Monitor and computer-use tools), which run inside a turn. The four files that start no
  session container are `AppStore.swift` (`bringUpTailnetNode`, the tailnet node's `ensureRunning`),
  `Container/ContainerManager+Product.swift` (the product manager's own forwarding), `MacVM/MacVMManager.swift` and
  `MacVM/MacVMWorkspaceExecProvider.swift` (macOS VMs). A new call, in a new file or in an existing one (`AppStore.swift` above all),
  fails the test. It is a source pin, not a behaviour test (subsection 3.3.15.4).
- `theEntryPointsOfTheTableStillReachTheController` (source): each AppStore function named in the table above still exists and still
  calls one of `start(prompt:`, `sendInput(`, `sendInputAfterCurrentRun(`, `resumeAfterHandoff(at:` or `preparedPrewarmRunSpec(`. It
  keeps the table true as the code moves.
- `aReadOnlyStoreStartsNoTurnFromItsEventPaths`: an `AppStore` over a temporary data root whose marker holds version 999 (the rig of
  `DataRootReadOnlyModeTests`), with one session and its controller; driving `monitorEventSink(for:)`, `obsidianEventSink(for:)` and
  the Orchestra supervisor recovery starts no backend. (Built; the first version of the suite lacked it, and the first review asked
  for it. Subsection 3.3.15.4 lists the two further cases built beside it.)

**Size: 1.0 engineer-day** (code 0.25; tests 0.5; one review and fix round 0.25). **Files, as planned:**
`Sources/NucleicCore/SessionController.swift`, four regions: `preparedContainerSpec()` (its first statement),
`prepareTurn(restartingAfterAutoship:)` (the first statement inside its task), `refusedTurnStream()` and the two members placed after
it, `sendInput(_:display:echoToTranscript:)` (one guard after the engine-switch guard); `Tests/NucleicCoreTests/ReadOnlyTurnGateTests.swift`
(new). No other file. It is built, tested and reviewed like any part (one macOS build, root `make test`, the Linux compile of
NucleicCore), by one writer. **Files, as built:** the same two files and one more, `Sources/NucleicCore/AppStore.swift` (one
statement), and `SessionController.swift` in seven regions instead of four (subsection 3.3.15.1). The cost as spent is not
recorded apart from the 1.0 of section 3.10.

##### 3.3.15.1 What the plan said, and what the code does

| The plan said | The code does |
|---|---|
| The check lives in the controller: `preparedContainerSpec()`, `prepareTurn`, `refusedTurnStream()` with two members, `sendInput` (four regions); `AppStore.swift` is not edited | Those four are built as specified, with a third member, the `ReadOnlyTurnRefusal` wrapper (below). Three further regions of `SessionController.swift` were added (`preparedPrewarmRunSpec()`, `refusesCheckpoint`, `finishRun`), and one statement in `AppStore.prepareStandbyBackend` |
| `readOnlyDataRootRefusal()` returns `DataRootReadOnlyError?` from `DataRootFormatVersion.verdict(forSessionDirectory:)` on the transcript's folder | Built as written (`SessionController.swift:2115`): a lock and a dictionary lookup for a registered root, with no file read and no new suspension point; for a transcript folder under no registered root, one uncached existence check of the marker in its grandparent per call (the marker itself is read once per process) |
| The refused turn ends with `DataRootReadOnlyError`'s text through `refusedTurnStream()` | It ends through `refusedTurnStream()` (`:2101`) with the same text, but wrapped: `consume` records `"\(error)"`, so a bare `DataRootReadOnlyError` would print in its debug form. `ReadOnlyTurnRefusal` (`:2128`, private, `CustomStringConvertible`) carries `refusal.errorDescription`. `readOnlyRefusalForTurn` (`:2124`) is set by `preparedContainerSpec()` (`:1871`) and by `prepareTurn` (`:2493`) and spent by `refusedTurnStream()` |
| A prewarm that is refused returns nil | `preparedPrewarmRunSpec()` returns nil and, in its `.refused` arm (`:2531`), clears `readOnlyRefusalForTurn`: no turn follows a prewarm, so nothing would spend the flag and it must not label a later refusal. In production the flag cannot leak (the prewarm controller is discarded and the verdict is fixed for the process); only tests re-register a root |
| A refused step handoff behaves like any refused turn | `resumeAfterHandoff(at:)` returns its error to the caller when `refusesCheckpoint` (`:4237`) says so, as it does for `StepResumeError` and `SessionHomeRefusal`. The plan did not list it; without it the method recorded an errored run and returned nil, and `AppStore+Transfer.swift`'s `noteStepHandoffContinued` logged "continued the paused turn at step N" for a turn that never ran. `ReadOnlyTurnRefusal` is now one of the errors `refusesCheckpoint` accepts. `refusesCheckpoint` has one caller, so no other refusal changes |
| The login read-back is not mentioned | `finishRun` (`:4595`) calls `syncCodexLoginBack()` and `syncGrokLoginBack()` only when `readOnlyDataRootRefusal()` is nil (`:4619`). No agent ran on a read-only root, so no login is adopted from a session home; a refused start used to run the read-back, which copies a newer `auth.json` from a sandboxed home into the host login (it writes nothing in the data root). On a writable root the order and conditions are unchanged |
| The standby prewarm is covered by the choke point | It is not; subsection 3.3.15.2 |

##### 3.3.15.2 The standby prewarm: why `AppStore` needed a line

The plan's table said the prewarm was covered by the choke point, and the first built version relied on it. A review found that it was
not. `AppStore.prepareStandbyBackend(_:)` builds the prewarm controller over a **temporary copy** of the peer's transcript, in the
process temporary folder, outside the registered sessions root (it sets `session.transcriptPath` to a
`standby-preparation-<UUID>.jsonl` file there, then reconstructs a controller and calls `preparedPrewarmRunSpec()`).
`readOnlyDataRootRefusal()` hands that folder to `DataRootFormatVersion.verdict(forSessionDirectory:)`, which treats the folder's
grandparent as the sessions root; that root is not registered and has no `format-version.json`, so the lookup answers "writable". On a
version-2 root, `reconcileStandbyPrewarm` has no verdict check and could elect this Mac as standby for a peer's chat; the controller's
gate would pass, `preparedPrewarmRunSpec()` would return a `RunSpec`, and `AgentPrewarmPolicy` would start a warm backend process. That
contradicted the plan's own claim ("prewarm returns nil, no standby"), and the first version's test missed it because its rig
registered the transcript's grandparent as a read-only root, which production never does for the prewarm copy.

The fix is one statement, the first line of `prepareStandbyBackend` (`AppStore.swift`): `guard !dataRootVerdict.isReadOnly else {
return nil }`, with a comment saying why. `dataRootVerdict` is set once in `AppStore.init` from the verdict cached at launch, so it is
never stale; the statement runs before the candidate lookup, the copy to the temporary folder, the revision lookup and the backend
factory, so none of those happens on a read-only root. The one caller, `reconcileStandbyPrewarm`, treats nil as "no standby for this
identity" (`AgentPrewarmPolicy` continues, the pending reservation is cleared by its `defer`, nothing is logged or retried). The
guard fixes this one case and not the general cause, which is that the controller's check fails open for any controller whose
transcript is neither under a registered root nor next to a marker; the other production cases (a row in another root, section 3.3.6,
developers only, where that root's own marker decides; a stale row after a Chat Storage move, whose transcript is gone so no controller
is built) are covered by their own paths. The prewarm copy's `transcriptPath` assignment is the only one in the code; the two places
that construct a controller (reconstruct and new chat) take the transcript from the row or the registered root.

##### 3.3.15.3 Every entry point against its check, and what can be observed

The table above (3.3.15, "Every entry point") gives the check that covers each entry, with the two callers the plan's table missed
(`LockWaitRecoveryMonitor.finish` and `ContextSwitchHandover.compose` through `beginPrivateTurn`, both ending in `sendInput`). What the
refusal looks like depends on how the entry handles an error, and the plan's text and drill got this wrong:

| Kind of entry | What the refusal does | What is observable |
|---|---|---|
| A start (`start(prompt:)`, the Orchestra and blocking workers), a resume, the queue flush | The turn ends through `refusedTurnStream()` | The read-only text as the turn's error event in the live chat; not saved, since the writer refuses |
| A step handoff (`pauseForHandoff`, `continueAfterHandoff`, `rerunResuscitatedStep`) | `resumeAfterHandoff(at:)` returns the error; `pauseForHandoff` throws regardless | The caller words it as `errorDescription` and the transfer log does not say the turn continued. The handoff's own note still says "Send a message to carry on", and that message is refused too |
| A send that `sendInput` throws, to a caller that handles the error: the context switch with a stashed draft, model-selection activation | The error reaches the caller | The caller interpolates the raw `DataRootReadOnlyError` (`"\(error)"`), so the user sees it in its debug form (two rare places) |
| A send that `sendInput` throws, to a caller that discards the error with `try?`: the Orchestra supervisor recovery (`briefOrchestraSupervisorOnRestart`), the Monitor and Obsidian sinks, mesh messages (`deliverMeshMessages`), the project-misroute resume (`resumeAfterProjectMisroute`), `LockWaitRecoveryMonitor.finish` | Nothing is echoed, queued or started; the error is dropped | **Nothing saved and no read-only text anywhere.** A recovered supervisor's chat shows only the unsaved note `briefOrchestraSupervisorOnRestart` adds (the "Restart recovery" note about its workers), and a Monitor watch's chat only its own `[Monitor: …]` note; neither says the data is read-only. An Obsidian sink adds no note, so nothing appears for it |
| The standby prewarm | `prepareStandbyBackend` returns nil | Nothing: no standby is prepared |
| The `requireWritable()` entries (`sendToSession`, `sendToOpenSession`, `sendInput(_:_:)`, `createSession`) | They refuse first, as before | The read-only notice, as before; G0 changes nothing here |

What the owner can therefore check is: for a start, a resume, a queue flush and a step handoff, the read-only text; for the sends that
throw to a caller that discards the error, only that **no backend call, no container and no changed worktree** follow, and the unsaved
note of the caller. The drill below says so.

##### 3.3.15.4 Tests and verification

`Tests/NucleicCoreTests/ReadOnlyTurnGateTests.swift` (suite "Read-only data root: no turn starts") holds **ten tests** (25 cases with
the parameterised ones), all Swift Testing, on temporary directories, with no container runtime. Waits are conditions polled with a
four-second deadline (`until`), not fixed sleeps:

| Test | What it proves |
|---|---|
| `everyTurnStartRefusesOnANewerRoot` (8 cases: `start`, `resume`, `conversationalSend`, `nonConversationalSend`, `queueFlush`, `resumeAfterHandoff`, `prewarm`, `eventSinkSend`) | On a root registered read-only, no backend call, no MCP resolution after the refusal, each refusal in its own form (thrown, recorded, returned or nil); refused before the echo and the queue |
| `aWritableRootStartsEachExactlyOnce` (the same 8) | On a writable root each entry reaches the backend exactly once: the gate refuses nothing else |
| `theStandbyPrewarmPreparesNothingOnlyOnAReadOnlyRoot` (2 cases) | Through a real `AppStore`, `prepareStandbyBackend` returns nil on a read-only root and a prepared standby on a writable one (the control, so the fixture reaches the guard's line); without the guard the read-only case fails |
| `aReadOnlyStoreStartsNoTurnFromItsEventPaths` | A store on a root stamped 999: the launch recovery of the interrupted supervisor, `monitorEventSink(for:)` and `obsidianEventSink(for:)` make no backend call and leave the supervisor's transcript byte-for-byte unchanged |
| `aWritableStoreStartsTurnsFromItsEventPaths` | The control: on a writable root the same paths do reach the backend |
| `theGateIsTheFirstStepOfPreparation` | By source order: the gate precedes `syncParentBeforeRestart(` in `prepareTurn`, precedes `cloudflaredSSHHost()` and `containerSpec(` in `preparedContainerSpec`, and precedes the queue append, `startConversationalTurn(` and `backend.send(` in `sendInput` |
| `theRefusalIsReturnedByTheHandoffAndSkipsTheLoginReadBack` | `refusesCheckpoint` names `ReadOnlyTurnRefusal`; the `.refused` arm of the prewarm clears the flag; both login read-backs follow the gate in `finishRun`; the gate has exactly four callers (`prepareTurn`, `preparedContainerSpec`, `sendInput`, `finishRun`) |
| `everyBackendCallInTheControllerIsGated` | The functions that call `backend.start(`, `backend.resume(` or `backend.send(` are exactly the five of the plan; `containerSpec(` is called only from `preparedContainerSpec()`, which only `prepareTurn` and `preparedPrewarmRunSpec` call; `prepareTurn` is called only by the four turn starts |
| `containerStartsHappenOnlyBehindTheGate` | The sixteen `ensureRunning(` call sites by file and function (subsection 3.3.15 above) |
| `theEntryPointsOfTheTableStillReachTheController` | Each AppStore function of the table still exists and still reaches a controller entry; `LockWaitRecoveryMonitor.finish` is in its list |

**Instead of a counting fake container manager.** The plan specified a fake container manager that counts calls, and no test has one.
The suite uses a counting backend (every `start`, `resume`, `resumeAt`, `send` and prewarm is recorded), a counting MCP launch
resolver (whose count shows that preparation stopped before the container spec's successors) and the source pin above. **What that
leaves unproven:** no test observes an `ensureRunning` call directly, so "no container starts" is shown by three indirect facts (the
backend, which starts a turn's container from a `RunSpec`, is never reached; the MCP preflight sits after the gate; and the pin lists
every call site, so a new start outside the gate fails the test). The pin is a source check: it does not run `ContainerControlPlane.bringUp`
or `preflightContainerMCP`, and it cannot tell that a listed site is itself reached only behind the gate (the tool handlers are
in-turn by construction). The drill's check of the container list is the only direct observation.

**The test review.** A review of the fix found one remaining looseness, listed in 3.3.15.6.

**Verification** (macOS, on the tree of `48790c6b7`): the new suite run four times; the app's full suite, **4,998** Swift Testing tests
and **136** XCTest tests, with one known issue and one known load-sensitive test that passes alone. **Not compiled on Linux at commit
time:** the build Mac was too close to its disk floor to make a scratch image for it. The change uses Foundation only and both reviews
read it as compiling on Linux and Windows by inspection; the next Linux pass compiles it, and that pass is the proof.

##### 3.3.15.5 What H2-G0 does not do

- **Builds that already exist.** Nothing can change them. Canary 1042 and earlier still start turns on a newer root through the
  unchecked paths of section 3.3.13. Builds cut from `48790c6b7` on carry the gate and go fully read-only on a newer root.
- **Writes without a turn on a read-only root are not gated.** None mounts the sessions root in a container. They are: the trunk
  commit at launch (`reconcileNvrsionTrunks` commits leftover changes); container and VM garbage collection, which deletes clones;
  transfer arrival and resuscitation materialisation (whether files land before the read-only database insert fails was not traced);
  the Hydrangea mirror store; standby lane staging; and the stamp that `DataRootFormatVersion.resolve()` writes when it finds a lower or
  corrupt marker through G0's fallback lookup.
- **Two rare places show the refusal in its debug form**: the context switch with a stashed draft, and model-selection activation
  (subsection 3.3.15.3).
- **The handoff's note** still says "Send a message to carry on", and on a read-only root that message is refused as well.
- **A failed transcript append stays silent.** The controller swallows it, as before; the refusal adds no log line.
- **The lookup answers "writable" for any transcript folder that is neither under a registered root nor beside a marker**; the
  prewarm copy was one such folder and has its own guard (subsection 3.3.15.2); none other exists in the code today, and a new one
  must be gated by its author.

##### 3.3.15.6 Follow-ups

- **Pin the scratch-tools file as a whole.** The pin `containerStartsHappenOnlyBehindTheGate` lists ten call sites in
  `Runtime/NucleicPlatformTools.swift` one by one, so a rename or a new tool handler there breaks it while catching nothing (those
  handlers run inside a turn, behind the gate by construction). The second review suggested allowing that file as a whole and keeping
  the file-and-function pairs for the rest. It is not done: it is to be done by the host git work (H3), which edits that file, so the
  pin changes once. The same review notes that the scan does not reset its "enclosing function" on a 4-space `var` or `init` line
  and misses an unqualified `ensureRunning(` call (a self-call in `WslcContainerEngine.swift`, on Windows).
- **The app-level event-path test** does not fail if only `sendInput`'s gate is removed: the store's controllers are conversational, so
  the send falls through to `startConversationalTurn`, then to `prepareTurn`, which refuses. It fails only if the controller is ungated as
  a whole; the controller test's `eventSinkSend` case pins `sendInput`'s gate. An optional tightening is to assert that the
  supervisor's history holds no refusal error event.
- **The wording of the handoff note** and the two debug-form places, if the owner wants them fixed.
- **The Linux compile** of NucleicCore, at the next Linux pass.

**The drill (H2-G0-O1).** On a Mac with a build that carries G0 (cut from `48790c6b7` or later), with an Orchestra worker interrupted
(quit mid-worker) and a Monitor watch running in a control chat: quit, copy `<data root>/format-version.json` aside, set its `version`
to 999, and launch. Expected: the read-only notice; **no backend call and no container**: no container appears in the app's container
list and none in the container service, and the Orchestra worker's worktree is unchanged. The supervisor's chat shows only the unsaved
"Restart recovery" note, and the watch's chat only its own `[Monitor: …]` note; **neither shows the read-only text**, because their
callers discard the error (subsection 3.3.15.3). To see the read-only text itself, start a worker or resume a chat by a path that
records a turn error (a start, a resume or a queue flush): it appears in the live chat and is not saved. Put the file back.

### 3.4 Frozen interfaces

Freeze before dispatch; part A compiles and is green on macOS and Linux before parts B, C, D, F and G are dispatched. Bodies are elided (a
`{ get }` marks a computed property); each declaration compiles as written once its body is supplied, against this tree with
H1-0 as committed (`0dbe9eb6d`, `d8425c3b9`).

**`Sources/NucleicCore/SessionStorageLayout.swift` (new, part A).** After H2, the only code that derives, prepares, moves or removes
a session home. The session directory and archive helpers stay where they are (section 3.9).

```swift
import Foundation
import HydrangeaCore
import HydrangeaRuntime

/// Where a session's agent home lives.
enum SessionHomeZone: String, Sendable, Equatable, CaseIterable {
    case sessionDirectory = "session-directory"   // <session directory>/claude-home
    case sharedControl = "shared-control"         // <registered root>/.control-homes/<id>
}

/// A home as a parent directory plus one entry name. Never resolved through links.
struct SessionHomeLocation: Sendable, Equatable {
    let zone: SessionHomeZone
    let parentPath: String
    let entryName: String
    var path: String { parentPath + "/" + entryName }
}

/// The record in `<session directory>/.home-zone` (section 3.3.2).
enum SessionHomeZoneMarker: Sendable, Equatable {
    case movingToSharedControl(homeIdentity: SessionFileOpen.Identity)
    case sharedControl

    static let fileName = ".home-zone"
    static let formatVersion = 1
    static let readLimit = 4096

    /// The marker's bytes, authenticated for `sessionID` under `key` (section 3.3.2).
    func encoded(sessionID: SessionID, key: Data) -> Data
    /// Nil for anything section 3.3.2 calls untrusted; `.failure(.homeRecord)` for an
    /// authenticated marker of another version or an unknown state.
    static func decoded(_ data: Data, sessionID: SessionID, key: Data)
        -> Result<SessionHomeZoneMarker, ClaudeSessionHomeScrub.HomeRefusal>?
    /// The exact bytes the `mac` covers: "nucleic-home-zone\n", then each field as
    /// "<UTF-8 byte count>:<bytes>\n" (`device` and `inode` empty for the shared state).
    static func signedMessage(
        version: Int, sessionID: SessionID, state: String, device: String, inode: String
    ) -> Data
}

enum SessionHomePreparation: String, Sendable, Equatable, CaseIterable {
    case inPlace = "in place"
    case created = "created"
    case moved = "moved into the shared area"
    case completedInterruptedMove = "completed an interrupted move"
    case freshAfterLoss = "made a fresh home; the earlier one was gone"
}

/// Side effects worth a log line (and, for `leftSharedControl`, a notice).
enum SessionHomeSetAside: String, Sendable, Equatable, CaseIterable {
    case foreignSharedEntry = "set aside an entry in the shared area that this session did not put there"
    case olderSessionDirectoryCopy = "set aside an older copy in the session directory"
    case leftSharedControl = "set aside its home in the shared area after leaving the shared container"
    case linkAtSessionDirectoryHome = "removed a link at the session-directory home"
    case nonDirectorySharedArea = "replaced a non-directory at the shared area"
    case untrustedMarker = "removed a home record that no Nucleic build wrote"
    case nonDirectoryAtSessionDirectoryHome = "set aside a non-directory at the session-directory home"
}

struct SessionHomePrepared: Sendable, Equatable {
    let location: SessionHomeLocation
    let outcome: SessionHomePreparation
    let notes: [SessionHomeSetAside]
    /// The session-directory home's path when this call moved it (`.moved`, `.completedInterruptedMove`).
    let movedFrom: String?
}

/// Points where a test stops the layout (a thrown error that is not a `SessionFileOpen.Failure`
/// simulates a crash) or makes the next system call fail (a thrown `SessionFileOpen.Failure`).
enum SessionHomeFaultPoint: String, Sendable, Hashable, CaseIterable {
    case beforeMarkerMoving, afterMarkerMoving, beforeHomeRename, beforeFallbackRename, afterHomeRename
    case beforeMarkerShared, afterMarkerShared, beforeSetAside, afterSetAside
    case beforeMarkerRemoval, beforeRemovalRename, afterRemovalRename, beforeRemovingEntry
}

typealias SessionHomeFaults = @Sendable (SessionHomeFaultPoint) throws -> Void

/// Public only so the public `SessionController.init` can take it; every member is internal.
public struct SessionStorageLayout: Sendable {
    static let sharedAreaName = ".control-homes"
    static let setAsideAreaName = ".superseded"
    static let sessionDirectoryHomeName = "claude-home"
    static let olderCopyPrefix = ".home-superseded-"
    static let markerKeyFileName = "session-home-marker.key"
    static let markerKeyLength = 32

    /// The registered sessions root, canonicalised once by `init`.
    let sessionsRoot: String
    /// Nil when the key cannot be read or created: section 3.3.2's refusals apply. A controller
    /// built without a layout (tests) gets a per-instance random key.
    let markerKey: Data?
    let faults: SessionHomeFaults?
    let now: @Sendable () -> Date
    let randomSuffix: @Sendable () -> String

    init(
        sessionsRoot: URL,
        markerKey: Data?,
        faults: SessionHomeFaults? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        randomSuffix: @escaping @Sendable () -> String = {
            String(SessionStorageWorkDirectory.randomName().prefix(8))
        }
    )

    static func isSafeComponent(_ name: String) -> Bool
    static func zone(sharedControl: Bool) -> SessionHomeZone
    /// Lexical: `path` starts with `directory + "/"` and holds no empty, "." or ".." component.
    static func isLexicallyInside(_ path: String, directory: String) -> Bool
    /// Reads `<secretsDirectory>/session-home-marker.key`, creating it on first use with an
    /// exclusive create and a no-replace `link` (section 3.3.2). Nil when it cannot be read or created.
    static func loadOrCreateMarkerKey(secretsDirectory: URL) -> Data?
    /// `path` is lexically inside `home` and reaches a regular file with no link at any component,
    /// walked from a descriptor on the home (section 3.3.8). Lexical check plus inspection on Windows.
    static func isRegularFileReachedWithoutLinks(_ path: String, inside home: SessionHomeLocation) -> Bool

    /// `<sessionsRoot>/.control-homes`: the shared container's only mount from the sessions root.
    var sharedAreaPath: String { get }

    /// Pure: no file system access. Refuses `.notSessionStorage` (section 3.3.6, first row).
    func homeLocation(sessionID: SessionID, transcriptPath: String, zone: SessionHomeZone)
        -> Result<SessionHomeLocation, ClaudeSessionHomeScrub.HomeRefusal>
    /// The real directories among the session's homes, shared first; the shared home only when an
    /// authenticated marker is moving or shared. Never creates, never removes (an untrusted marker
    /// counts as absent and is left), never resolves a link, never moves.
    func existingHomes(sessionID: SessionID, transcriptPath: String) -> [SessionHomeLocation]
    /// Tables HS and HP. Logs section 3.3.12's lines.
    func prepareHome(
        sessionID: SessionID, transcriptPath: String, zone: SessionHomeZone, sessionTag: String,
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) -> Result<SessionHomePrepared, ClaudeSessionHomeScrub.HomeRefusal>
    /// The shared home and the session's set-aside entries (section 3.3.5). Returns how many were removed.
    @discardableResult
    func removeHomes(sessionID: SessionID, log: any HydrangeaLogSink = NucleicLogSink.claudeAuth) -> Int
}

#if !os(Windows)
/// Descriptor-relative removal (section 3.3.5). Opens `name` without following a link and removes it
/// with the walk behind `SessionStorageWorkDirectory.removeContents(ofDirectory:atPath:)`, whose depth
/// fallback part A changes; no second walk exists. Also used by landing 2's prune.
enum SessionTreeRemoval {
    /// Removes `name` in the directory open at `directory`, never following a link. False when it stopped.
    static func remove(_ name: String, in directory: Int32, faults: SessionHomeFaults?) -> Bool
}
#endif
```

**`ClaudeSessionHomeScrub.HomeRefusal` gains five cases** (part A, in `ClaudeSessionHomeScrub.swift`, the enum only):
```swift
case sharedArea = "the shared home area is not a directory of this user"
case homeRecord = "the home location record is from a newer build or cannot be checked"
case otherVolume = "the chat's storage is on another volume than Chat Storage"
case notSessionStorage = "the chat's transcript is not in its own session folder"
case moveFailed = "the home could not be moved into the shared area"
```

**`SessionStorageWorkDirectory` gains one function** (part A, appended to `SessionStorageWorkDirectory.swift`, which H1-0 added in
`d8425c3b9`):
```swift
/// Ends `operation`'s bookkeeping without removing anything: closes its held descriptor, which
/// releases its lock, so the next start-up sweep removes whatever is left in it.
static func leaveOperationForSweep(_ operation: URL)
```
(`beginOperation(sessionsRoot:)` and `endOperation(_:)` are static on the type at `:195` and `:200` and forward to the shared
instance, so the new function is static too and forwards the same way.) Part A also changes, with no declaration change, the private
walk behind `removeContents(ofDirectory:atPath:)` (`:517-604`): its depth fallback renames a sub-tree below `descriptorDepthLimit` to
the top of the tree being removed instead of removing it by path (`removeDeepSubtree` and its call of
`SessionStorageArchiver.deleteTree` are deleted), plus the `fstatat` decision after a failed open, one more pass after `ENOTEMPTY`,
and an optional fault hook (section 3.3.5). `sweepLocked(_:sessionsRoot:)` and `sweepEntry` are **not** changed: they already remove
leftovers through that walk under the operation's lock (H2-D52).

**`ClaudeSessionHomeScrub.verifiedHome` gains a location form** (part B):
```swift
static func verifiedHome(
    location: SessionHomeLocation, sessionTag: String,
    log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
) -> Result<VerifiedHome, HomeRefusal>
```
It applies E1's rules to (parent, entry); a failing parent refuses `.sessionDirectory` for the session-directory zone and
`.sharedArea` for the shared zone. `VerifiedHome`'s fields keep their names; for a shared home, `sessionDirectoryIdentity` holds
the shared area's identity (documented on the type). The transcript form builds the session-directory location and delegates.

**`Sources/NucleicCore/Container/ContainerMountGuard.swift` (new, part C):**
```swift
import Foundation
import HydrangeaWorkspaces

enum ContainerMountRefusal: String, Error, Sendable, Equatable, CaseIterable {
    case coversNucleicData = "a folder this chat's container would see holds Nucleic's own data"
    case coversHostLogins = "a folder this chat's container would see holds this Mac's own agent logins"
}

/// Public only so the public `SessionController.init` can take it; every member is internal.
public struct ContainerMountProtectedRoots: Sendable, Equatable {
    let nucleicData: [String]   // as configured, absolute; resolved by `refusal` at every call (section 3.3.7)
    let hostLogins: [String]    // `~/.claude`, `~/.codex`, `~/.grok`, `~/.ssh` of `hostHome`, likewise; empty only in `.minimal`
    /// Always includes the four login folders (the owner's answer to H2-Q5): there is no setting.
    static func current(
        locations: ResolvedStorageLocations,
        hostHome: String = NSHomeDirectory()
    ) -> ContainerMountProtectedRoots
    /// For a controller built without one (tests): the sessions root and its work directory.
    static func minimal(sessionsRoot: URL) -> ContainerMountProtectedRoots
}

enum ContainerMountGuard {
    static let platformIsCaseInsensitive: Bool
    /// `exempt` and `exemptIfReadOnly` hold the same strings the spec put in its mounts, matched
    /// exactly before anything is resolved; a mount in `exemptIfReadOnly` is exempt only when its
    /// `readOnly` is true. `mounts` may hold sources the caller checks without mounting them (the
    /// session VMs' share roots, section 3.3.7). Every other mount source and every protected root
    /// goes through `resolvedForm` at this call, then `comparisonForm`.
    static func refusal(
        mounts: [ContainerSpec.Mount], exempt: Set<String>, exemptIfReadOnly: Set<String>,
        protected: ContainerMountProtectedRoots,
        caseInsensitive: Bool = ContainerMountGuard.platformIsCaseInsensitive
    ) -> ContainerMountRefusal?
    /// `GitOperationSafety.canonicalPathResolvingExistingPrefix(path)`: `realpath(3)` of the
    /// longest existing prefix, the missing tail appended unchanged (section 3.3.7, step 1).
    static func resolvedForm(_ path: String) -> String
    /// The form compared (section 3.3.7, steps 2 and 3): on macOS a leading "/System/Volumes/Data"
    /// stripped, Unicode canonical decomposition, and case folded when `caseInsensitive`.
    static func comparisonForm(_ canonicalPath: String, caseInsensitive: Bool) -> String
    /// Whole components: equal, `mountPath` inside `root`, or `root` inside `mountPath`.
    static func overlaps(_ mountPath: String, _ root: String, caseInsensitive: Bool) -> Bool
}
```

**`SessionController` (part B):**
```swift
public init(
    /* every existing parameter unchanged, then, directly before `now:` */
    storageLayout: SessionStorageLayout? = nil,
    mountProtection: ContainerMountProtectedRoots? = nil,
    now: @escaping @Sendable () -> Date = { Date() }
)
/// The stored Codex rollout path, only when it lies inside one of the session's existing homes
/// (sandboxed sessions) and is a regular file; for host runs, the stored path when it exists.
func containedCodexRolloutPath() -> String?
```
With `storageLayout` nil the controller builds one from its transcript's grandparent (today's behaviour, for tests and any
construction outside `AppStore`); with `mountProtection` nil it uses `.minimal(sessionsRoot:)`. There is no static registry.

**`AppStore` (part D)** holds `let sessionStorageLayout: SessionStorageLayout` and
`let containerMountProtection: ContainerMountProtectedRoots`, set in `init` beside `DataRootFormatVersion.registerSessionsRoot`; the
layout gets `SessionStorageLayout.loadOrCreateMarkerKey(secretsDirectory: NucleicPaths.secretsDirectory)`, read once per process.
Only the two `SessionController(` constructions in `AppStore.swift` (`:6306`, `:15228` on 2026-11-15; `:6338` in
`reconstructController` and `:15260` in `createSession` at `f21ac7ec7`) exist in production, and both pass the layout, so the
per-instance random key of the fallback is used by tests only.

**`SessionController` (H2-G0, before H2):** the three private members of section 3.3.15 (subsection 3.3.15.1),
`readOnlyDataRootRefusal()`, `readOnlyRefusalForTurn` and the `ReadOnlyTurnRefusal` wrapper, verbatim. They consume only `DataRootFormatVersion.verdict(forSessionDirectory:)`, `Verdict` and
`DataRootReadOnlyError`, which exist in this tree.

**`StorageRelocationError` (part C)** gains `case destinationVisibleToContainers`, with the message "Nucleic's data can't be kept in
a folder its containers can see (the Nucleic Control folder or an agent's login folder). Choose another folder."

**`Sources/NucleicCore/SessionRootLinkScan.swift` (new, part K).** Independent of part A's layout type; it consumes only H1-0's
`SessionFileOpen` and `SessionStorageWorkDirectory.randomName()`, which exist in this tree. Section 3.3.14 is its specification.
```swift
import Foundation
import HydrangeaRuntime

/// The one-time scan of the sessions root (section 3.3.14).
enum SessionRootLinkScan {
    static let recordFileName = "sessions-link-scan-v1.json"
    static let renamedPrefix = ".not-a-session-"
    static let recordVersion = 1
    static let recordReadLimit = 4096

    /// The record's JSON shape: keys `completedAt` (ISO 8601), `examined`, `renamed`, `version`.
    struct Record: Codable, Sendable, Equatable {
        var version: Int
        var completedAt: Date
        var examined: Int
        var renamed: Int
    }

    enum Incomplete: String, Sendable, Equatable, CaseIterable {
        case rootUnreadable = "the sessions root could not be listed"
        case entryUnreadable = "an entry could not be examined"
        case renameFailed = "an entry could not be renamed"
        case recordNotWritten = "the record could not be written"
    }

    enum Outcome: Sendable, Equatable {
        case skippedReadOnlyRoot
        case alreadyDone
        case noSessionsRoot
        /// `renamedTags`: the first 8 characters of each renamed entry's name.
        case completed(examined: Int, renamedTags: [String])
        case incomplete(Incomplete, examined: Int, renamedTags: [String])
    }

    /// Points where a test stops the scan (a thrown error that is not a `SessionFileOpen.Failure`
    /// simulates a crash and propagates) or makes the next system call fail (a thrown
    /// `SessionFileOpen.Failure`, which gives `.incomplete`).
    enum FaultPoint: String, Sendable, Hashable, CaseIterable {
        case beforeListing, beforeRename, afterRename, beforeRecord
    }
    typealias Faults = @Sendable (FaultPoint) throws -> Void

    /// Exactly a string `UUID(uuidString:)` accepts: no leading dot, no suffix.
    static func isSessionIDName(_ name: String) -> Bool
    /// `<dataRoot>/sessions-link-scan-v1.json` is a regular file that decodes to a `Record` of version 1.
    static func isDone(dataRoot: URL) -> Bool

    /// Throws only what `faults` throws that is not a `SessionFileOpen.Failure`; production passes none.
    @discardableResult
    static func runIfNeeded(
        sessionsRoot: URL, dataRoot: URL, verdict: DataRootFormatVersion.Verdict,
        faults: Faults? = nil,
        now: @Sendable () -> Date = { Date() },
        randomSuffix: @Sendable () -> String = { String(SessionStorageWorkDirectory.randomName().prefix(8)) },
        log: any HydrangeaLogSink = NucleicLogSink.claudeAuth
    ) throws -> Outcome
}
```
**`DataRootFormatVersion` (part K):** the declaration and doc comment of `currentVersion` as written in section 3.3.13, nothing else.
**`AppStore.loadSessions(deferringStartupMaintenance:)` (part D):** one call to `SessionRootLinkScan.runIfNeeded(sessionsRoot:
storageLocations.sessions, dataRoot: storageLocations.dataRoot, verdict: dataRootVerdict)`, as `try?` inside a detached task that is
awaited, directly before `await repairRelocatedSessionTranscriptPaths()`.

**Public surface.** No hydrangea `public` or `package` declaration is added or changed, and no file under `hydrangea/Sources` is
edited by H2: its only hydrangea edit is part F, in the Claude plugin target (`hydrangea/Plugins/HydrangeaPluginClaude/`) and its
test target. In NucleicCore (the app's module, not the
SDK) two structs become `public` with internal members, and `SessionController.init` and `StorageRelocationError` gain the items
above.

### 3.5 The parts

A part owns only the regions listed; no line belongs to two parts. Each region names its function; line numbers are those of
2026-11-15 and are re-read at dispatch (H1-0 and R1 have since been committed, 2026-11-16). Step 0 confirmed every region at
`f21ac7ec7`; the tip's lines are in sections 3.2.2 and 3.9 where they differ. **One writer of `Sources/NucleicCore/AppStore.swift` per
landing: part D in landing 1; in landing 2 no part edits it; H2-G0 edited it in one place only, one guard in `prepareStandbyBackend`
(section 3.3.15.2), and is already committed.**

#### 3.5.0 H2-G0, before H2 (1.0 day; BUILT, `48790c6b7`, 2026-11-16)

Section 3.3.15 is its specification and, as built, its record. It was one part with one writer, independent of every part below and
of H3, and landed on its own, before H2's freeze. The table gives the regions as planned and, in the last column, as built; the
lines are those of `48790c6b7`.

| File | Region as planned | As built |
|---|---|---|
| `Sources/NucleicCore/SessionController.swift` | `preparedContainerSpec()` (`:1869-1892`): one check as its first statement; `prepareTurn(restartingAfterAutoship:)` (`:2458-2477`): the same check as the first statement inside its task; `refusedTurnStream()` (`:2095-2099`): the read-only refusal first; directly after it, the two new members; `sendInput(_:display:echoToTranscript:)` (`:2700-2744`): one guard after the engine-switch guard | Those four (`:1871`, `:2493`, `:2102`, `:2746`), with three new members after `refusedTurnStream()` (`readOnlyDataRootRefusal()`, `readOnlyRefusalForTurn`, `ReadOnlyTurnRefusal`), and three more regions: the `.refused` arm of `preparedPrewarmRunSpec()` (`:2531`), `refusesCheckpoint` (`:4240`), and the condition around the login read-back in `finishRun` (`:4619`) |
| `Sources/NucleicCore/AppStore.swift` | none | one statement, the first line of `prepareStandbyBackend` (section 3.3.15.2) |
| `Tests/NucleicCoreTests/ReadOnlyTurnGateTests.swift` | new file: the tests of section 3.3.15 | new file, ten tests, 724 lines (section 3.3.15.4) |

The plan said: must not touch anything else, `AppStore.swift` included. The first review showed that rule could not hold for the
standby prewarm, and the one line was added when it did. Part B later edits `SessionController.swift` in other regions (the home
block, the shared mount, the guard call, `claudeHomePath()`, `SessionHomeRefusal`, `locateNativeTranscript`, the `sessionStarted` arm),
none of which G0 touches; part B's author re-reads the file at dispatch. Every test is Swift Testing, uses temporary directories and injected seams, waits on
conditions with deadlines rather than sleeps, and needs no container runtime. No test name, fixture or log line holds a token, key or
login value.

#### 3.5.1 Landing 1: the security gain

**Step 0 (supervisor, 0.25 day, read-only): carried out on 2026-11-16** against `f21ac7ec7`; its findings are applied throughout
this section (H2-D48 to H2-D55). What it could not settle read-only stays with the drills: virtiofs handles (open point 2), engines
and dot directories (3), Windows (4, 5), exFAT (12), `realpath` on non-ASCII names (17), Grok and the ACP agents (1).

**Part A: the layout type (5.0 days).** Starts at once after the freeze; compiled and green on macOS and Linux before B, C, D, F
and G go out. Part K (below) needs nothing from A and starts with it.

| File | Region |
|---|---|
| `Sources/NucleicCore/SessionStorageLayout.swift` | new file: every declaration of section 3.4's first block, the marker signature and the key's creation, the POSIX implementation and the Windows branch |
| `Sources/NucleicCore/Claude/ClaudeSessionHomeScrub.swift` | the `HomeRefusal` enum only (`:152-158`): the five new cases |
| `Sources/NucleicCore/SessionStorageWorkDirectory.swift` | `leaveOperationForSweep(_:)`, appended after `endOperation(_:)` (`:200`); the doc comment of `descriptorDepthLimit` (`:122-129`); the doc comment of `removeContents(ofDirectory:atPath:)` and the private walk below it, `removeContents(ofDirectory:atPath:depth:maxHeld:)` (`:517-590`): the depth fallback by rename to the top, the `fstatat` decision after a failed open, the second pass after `ENOTEMPTY`, the fault hook; `removeDeepSubtree(atPath:as:)` (`:596-604`): deleted. `sweepLocked` and `sweepEntry` are not edited (section 3.3.5) |
| `Tests/NucleicCoreTests/SessionStorageLayoutTests.swift` | new file |
| `Tests/NucleicCoreTests/ClaudeSessionHomeScrubTests.swift` | `theClosedVocabulary` only (`:1011-1022`; `:1012` at `f21ac7ec7`): the `HomeRefusal` list gains the five new raw values |
| `Tests/NucleicCoreTests/SessionStorageArchiverScratchTests.swift` | H1-0's two depth tests only, `aTreeDeeperThanTheDescriptorBoundIsRemovedCompletely` (`:1039`) and `aFortyLevelRemovalNeverHoldsMoreDescriptorsThanTheBound` (`:1098`): they must still pass unchanged in what they assert (complete removal, `maxDescriptorsHeld == descriptorDepthLimit`, the kept file untouched); their comments that say "only then by path" are corrected |

Consumes: `SessionFileOpen` (H1-0), `SessionStorageWorkDirectory.beginOperation`/`randomName`, `SecretFile.createDirectory(at:)`
and `SecretFile.write` (HydrangeaCore), `HMAC<SHA256>` (CryptoKit or swift-crypto), `HydrangeaLogSink`. Provides: section 3.4's first
three blocks. Must not touch anything else. Without the `theClosedVocabulary` row, root `make test` would be red until part B lands,
because that test pins the exact `HomeRefusal` list.

Tests (each builds a temporary sessions root with a sentinel directory `outside/` beside it whose bytes, modes and entries must be
identical afterwards; layouts are constructed explicitly with injected `faults`, `now` and `randomSuffix`):
- `sharedTargetRowsMatchTableHS`: parameterised over HS1 to HS13 with HS8a and HS8b; asserts outcome, notes, final entries and marker
  bytes, and that a moved home keeps its device, inode and bytes.
- `aMovedHomeIsKeptWhenASessionDirectoryHomeReappears` (HS8 with matching identity): a crash at `afterHomeRename`, then a re-created
  `claude-home` in the session directory; the next run keeps the shared home (same identity and bytes) as the home, the re-created
  copy becomes an older copy, the marker is *shared*, and nothing is in the set-aside area. Proves the identity decides, not which
  directories exist.
- `sessionDirectoryTargetRowsMatchTableHP`: HP1 and HP2, including the note and the removed marker.
- `everyCrashPointLeavesAStateTheNextRunFinishes`: for each fault point and each row that reaches it, a thrown non-errno error stops
  the run; a second run without faults reaches the row's final state (table HC); nothing outside changes; no home is lost.
- `anInjectedErrnoRefusesAndRemovesNothing`: `EXDEV`, `EACCES`, `EBUSY` and `EIO` at `beforeHomeRename` give `.otherVolume` or
  `.moveFailed` and leave every entry in place.
- `aSharedHomeAppearingBeforeTheRenameIsNeverReplaced`: the fault hook creates a directory at the target at `beforeHomeRename`; that
  directory is set aside, the real home moves, the retry happens once. Holds on macOS and Linux because the point precedes the
  absence check.
- `aVolumeWithoutNoReplaceRenameFallsBackSafely` (macOS; the hook throws `ENOTSUP` at `beforeHomeRename`, standing in for
  `renameatx_np`): the home moves by the fallback. With an empty directory planted at `beforeFallbackRename` the home still moves and
  keeps its identity; with a non-empty directory or a link planted there the planted entry is set aside and the retry moves the home;
  `outside/` is unchanged. Proves `ENOTSUP` does not refuse every control turn and that the fallback can replace only an empty
  directory.
- `aForeignSharedHomeNeverEntersTheSessionDirectory`: after every row, no entry of the session directory has the planted directory's
  identity.
- `aPlantedSharedAreaLinkOrFileIsReplacedWithoutTouchingItsTarget`: a link to `outside/` and a regular file at `.control-homes`.
- `anUntrustedMarkerIsRemovedAndNeverDecides`: inputs a FIFO, a link to a valid marker in `outside/`, a directory, 4,097 bytes,
  unparseable bytes, a marker lacking a required key, another session's validly signed marker, a marker with a wrong `mac`, and a
  marker signed under another key; each is removed (the directory renamed aside), noted `untrustedMarker`, and the row is the absent
  row; the link's target is unchanged; each call returns within 10 seconds (a watchdog fails the test otherwise).
- `aNewerAuthenticatedMarkerRefusesWithoutMoving` (version 2, and version 1 with an unknown state, both correctly signed) and
  `aMissingKeyRefusesWithoutMoving` (a layout with `markerKey` nil: a shared turn refuses `.homeRecord`; a per-session turn with no
  marker runs).
- `aPrePlantedSharedMarkerAndHomeAreNeverAdopted` (a planted marker): a forged `{"state":"shared-control","version":1}` plus a planted
  `.control-homes/<id>`; the real home moves, the planted directory is in the set-aside area, and no older copy is made. The same
  with a forged *shared* marker in a per-session session's directory: `existingHomes` returns only the session-directory home and the
  turn is HP1. Proves no marker written before the update decides provenance.
- `aNonDirectoryAtTheSessionDirectoryHomeIsSetAside`: a file, a FIFO and a Unix socket at `claude-home`; each is renamed to an
  older-copy name, noted `nonDirectoryAtSessionDirectoryHome`, and the turn runs. Proves a planted non-directory no longer locks the
  chat out.
- `markerBytesAreExactAndTemporaryFilesAreCleaned`: the exact encoding of both states under a fixed key (signed message and `mac`
  included); a leftover `.home-zone.<UUID>.tmp` file and link are unlinked, a directory with that name is left.
- `theMarkerKeyIsCreatedOnceUnderARace`: eight concurrent `loadOrCreateMarkerKey` calls on an empty `Secrets` directory all return the
  same 32 bytes, the file is mode 0600, no temporary file remains; a link, a directory or a 31-byte file at the key's name gives nil.
  Proves two app processes creating the key at once agree on it (the race goes through `link`, which conflicts across processes as it
  does across threads).
- `aLostKeySetsMovedHomesAsideAndKeepsThem`: move a home under key K1, then prepare it under K2; the marker is removed, the old shared
  home is in the set-aside area with its bytes, a fresh home is made; after the manual recovery of section 3.3.2 (the set-aside copy
  renamed to `<session directory>/claude-home`, the fresh home removed) the next run is HS1 and moves it back.
- `twoLayoutsPreparingOneSessionAtOnceDeleteNothing` (two processes at once, simulated by two layout instances on two threads with
  the same key, synchronised at fault points): for every interleaving the test drives, exactly one real directory is the home, every
  other copy is in the set-aside area or an older copy, the marker verifies, and the total of files and bytes across all copies equals
  the original. Proves the corrected claim of section 3.3.3 ("never deletes; one copy may be set aside").
- `aSetAsideAreaSwappedForALinkNeverReceivesAnEntry`: at `beforeSetAside` the hook replaces `.superseded` with a link to `outside/`
  (and, in a second case, with a file); the entry lands inside the shared area or the turn refuses `.sharedArea`; `outside/` is
  unchanged. Also run through `removeHomes`: the listing of step 3 never lists `outside/`.
- `aRolloutPathThroughALinkInsideTheHomeIsRefused`: `isRegularFileReachedWithoutLinks` is false for a path whose intermediate component
  (`.codex`) is a link to `outside/` and whose final component is a link, and true for the same path with real directories.
- `setAsideNamesAreDistinctUnderAFixedClock`: a fixed `now` and a suffix sequence with one repeat.
- `aTranscriptOutsideItsOwnSessionDirectoryIsRefused`: the standby shape, an id mismatch, unsafe ids (empty, `.`, `..`, `/`, NUL,
  256 bytes).
- `aRowInAnotherRootOnTheSameVolumeMoves` and `aRowOnAnotherVolumeIsRefused` (the second through an injected `EXDEV`).
- `existingHomesNeverCreatesAndIgnoresAnUnrecordedSharedHome`; `existingHomesNeverResolvesALink`.
- `removeHomesRemovesTheSharedHomeAndItsSetAsideEntriesOnly`: other sessions' entries and `outside/` untouched.
- `removalNeverFollowsALinkSwappedInMidWalk`: at `beforeRemovingEntry` the hook swaps a subdirectory for a link to `outside/`.
- `aStoppedRemovalIsLeftForTheSweep`: a directory the removal cannot open; the operation directory remains after the call, and
  `endOperation` was not used.
- `theSweepRemovesLeftoversWithoutFollowingLinks`: a leftover operation directory holding a subdirectory that a hook swaps for a link
  to `outside/` mid-walk, once above and once below level 16; the sweep removes the leftover and `outside/` is unchanged; an orphaned
  staged unpack is still kept.
- `theDepthFallbackRenamesToTheTopAndNeverGoesByPath`: a leftover 100 levels deep with a file at every level; the walk removes it
  completely in at most eight passes, never holds more than `descriptorDepthLimit` descriptors, and never calls
  `SessionStorageArchiver.deleteTree` (a test hook counts calls); a sub-tree swapped for a link to `outside/` between its rename to
  the top and its next listing is unlinked, not followed.
- `leavingAnOperationForTheSweepReleasesItsLock`: after `leaveOperationForSweep`, a second sweep's non-blocking `flock` on the
  operation directory succeeds, and the directory is still there until that sweep removes it.
- `everyLogLineIsFromTheClosedSetAndNamesNoPath`; `isSafeComponentTable`; `isLexicallyInsideTable`.
- `markerEncodingRoundTrips`: both states, with identities including `UInt64.max`, `0` and a sign-extended negative `Int32` device;
  decoding gives back exactly the same `Identity`. Proves the 64-bit identity never passes through a `Double`, which would make HS6
  set aside a real home.

**Part B: turn setup and the controller's own consumers (2.75 days).** Edits against the freeze; compiles once A is green.

| File | Region |
|---|---|
| `Sources/NucleicCore/SessionController.swift` | stored properties beside `sessionHomeRefusalForTurn` (`:182-186`): `storageLayout`, `mountProtection`, `turnHomeLocation`; `init` (`:215-245`): the two parameters and their assignment; `containerSpec`'s doc comment (`:1419-1438`); the home block (`:1454-1498`): `prepareHome` with `SessionStorageLayout.zone(sharedControl: shared)`, then `verifiedHome(location:)`, `turnHomeLocation`, the rollout-prefix rewrite when `movedFrom` is set, the HP2 notice (combined with the scrub's notice at `:1655`, never overwriting it); in the `if shared` branch, the sessions-root mount (`:1688-1690`) replaced by `storageLayout.sharedAreaPath`, and the comment at `:1698-1705`; the guard call directly before `return ContainerSpec(` (`:1827`), passing the spec's mounts plus a read-write `ContainerSpec.Mount` for each of `vmShareRoots` not already among them (checked only, never added to the spec; section 3.3.7); `claudeHomePath()` (`:2050-2064`) returning `turnHomeLocation?.path`, else the session-directory location; `SessionHomeRefusal` (`:2066-2078`): a description per refusal kind, mount refusals included; `locateNativeTranscript` (`:3174-3199`): `storageLayout.existingHomes(...)` for the sandboxed case, never `canonical` of a home; the `sessionStarted` arm (`:4350-4353`): the containment of section 3.3.8; the new `containedCodexRolloutPath()`, placed after `transferPayloadInventory` |
| `Sources/NucleicCore/Claude/ClaudeSessionHomeScrub.swift` | `verifiedHome` and its doc comment (`:180-244`): the location form, the transcript form delegating; `VerifiedHome`'s doc comment (`:141-150`) |
| `Sources/NucleicCore/AppStore+HydrangeaGate.swift` | `hydrangeaGateCredentialPaths(_:)` (`:215-225`): the first of the controller's existing homes, no `canonical` |
| `Tests/NucleicCoreTests/SessionControllerTests.swift`, `ClaudeSessionHomeScrubTests.swift` | appended cases only (not `theClosedVocabulary`, which is part A's); the source-order tests at `SessionControllerTests.swift:510` and `:606` updated to the new call; in `SessionControllerTests.swift`, `RefusedHomeRig` (`:676-735`) and its five tests (`:743`, `:755`, `:767`, `:783`, `:809`), below |
| `Tests/NucleicCoreTests/SessionHomeTurnSetupTests.swift` | new file |

Consumes: part A's layout; part C's guard and protected roots. Provides: the `SessionController` declarations of section 3.4. Must not
touch: `AppStore.swift`, the archiver files, the Codex and Grok branches of `containerSpec` (`:1534-1610`, H1-0's), every hydrangea
file.

Tests (the existing isolated container-settings trait, with the service switched on for these cases only and a fake container
manager; no runtime):
- `aSharedSpecMountsOnlyTheSharedAreaFromTheSessionsRoot`: no mount equals or contains the root; the shared area is mounted at its own
  path.
- `aSharedSpecPointsHomeAtTheSharedHome`: `HOME` and `CLAUDE_CONFIG_DIR`.
- `aPerSessionSpecIsUnchanged`: the same mounts and environment as before H2, compared field by field.
- `aMountCoveringNucleicDataRefusesTheTurn`: a sandboxed project rooted at the temporary data root; the refusal stream and message.
- `theReadBackUsesTheTurnsOwnHome`: after a move, `claudeHomePath()` returns the shared home.
- `aReportedRolloutOutsideTheHomeIsIgnored` and `aMovedRolloutPathIsRewritten`.
- `theLaneRefusesARolloutReachedThroughALinkInTheHome` (a rollout path through a link): a stored path lexically inside the shared home
  whose `.codex` is a link to `outside/`; `containedCodexRolloutPath()` returns nil. Proves the lane does not stream a file outside
  the home through an intermediate link present at check time.
- `locateNativeTranscriptFindsTheSharedHomeWithoutResolvingLinks`: a link at the shared home's name is not followed.
- `leavingTheSharedContainerPostsTheNotice`.
- `theLocationFormOfVerifiedHomeMatchesTheTranscriptForm` (scrub tests).
- `aVMShareRootCoveringNucleicDataRefusesTheTurn`: a control session whose project root (outside `controlBase`, built by hand) is the
  temporary data root; the shared spec's own mounts pass, the share root does not, and the turn is refused with the data message; the
  spec carries no extra mount.
- `aHostRunIsOfferedNoContainerOrVMTools`: for a session of a project with no sandbox, and for one with the container service off, the
  `RunSpec` has `allowAgentContainers`, `allowMacVMExec`, `allowMacVMComputer`, `allowLinuxVMExec` and `allowLinuxVMComputer` all false.
  Pins the fact section 3.3.7 relies on for scratch containers and VMs.
- **The five tests of `RefusedHomeRig` change** (step 0 found them; they were missing from this list). The rig (`:676-735`) builds a
  control project (`controlledProject()`, `:106-113`) whose `<session directory>/claude-home` is a regular file, so that E1 refuses
  `.home`. After part B, preliminary step 6 sets such a file aside and the turn runs, so the trigger no longer refuses. The rig's
  trigger becomes a layout whose `markerKey` is nil, passed through the new `storageLayout:` parameter (a shared turn then refuses
  `.homeRecord` at preliminary step 5). Afterwards each test asserts what it asserts today, with that reason: the start (`:743`), the
  resume (`:755`) and the conversational turn (`:767`) never start the backend and end with the refusal's text naming
  `.homeRecord`'s raw value; the step handoff (`:783`) returns the refusal and starts nothing; the prewarm (`:809`) yields no spec. One
  case is appended to the rig with the old trigger, `aFileAtTheSessionDirectoryHomeNoLongerRefusesTheTurn`: the turn runs, and the file
  is in the session directory under a `.home-superseded-*` name with its bytes.
- **Must still pass unchanged:** `ClaudeSessionHomeScrubTests.swift:1118`, which calls the transcript form of `verifiedHome` directly
  with a file at `claude-home` and expects `.home`. `verifiedHome` keeps E1's rule; only `prepareHome` sets the file aside.

**Part C: the mount guard and the relocation check (1.75 days).**

| File | Region |
|---|---|
| `Sources/NucleicCore/Container/ContainerMountGuard.swift` | new file |
| `Sources/NucleicCore/Storage/StorageRelocator.swift` | `StorageRelocationError`: the new case and its `errorDescription` arm (`:48-97`); in the private `plan(domain:source:destination:)`, one check after the `destinationInsideSource` guard (`:238-240`) |
| `Tests/NucleicCoreTests/ContainerMountGuardTests.swift` | new file |

Step 1: confirm that no `switch` over `StorageRelocationError` outside `StorageRelocator.swift` must change (none found on 2026-11-15;
step 0 confirmed it on 2026-11-16: tests only use `#expect(throws:)`; the `destinationInsideSource` guard is at `:239`). Consumes
`GitOperationSafety.canonicalPathResolvingExistingPrefix(_:)` (internal, `Git/GitOperationSafety.swift:248`) for `resolvedForm`, and does
not edit that file. Must not touch `SessionController.swift` or `NucleicPlatformTools.swift` (the scratch containers are H3 part G's,
section 3.3.7).

Tests: `aProjectAtHomeLibraryOrTheDataRootIsRefused`; `aProjectInsideTheSessionsRootIsRefused`;
`theControlBaseANormalRepositoryAndASiblingWorktreeBaseAreAllowed`; `exemptPathsAreExemptOnlyExactly` (a parent of the shared area is
refused); `componentsAreComparedWhole`; `caseIsIgnoredOnlyWhereThePlatformIgnoresIt`; `canonicalPathsOnBothSides` (`/var` against
`/private/var` in both directions, one side spelled as `GitWorktreeManager.canonical` gives it and the other as `realpath` does, a
trailing slash); `anAbsentProtectedRootIsResolvedThroughItsExistingParent` (the temporary home is reached through a link; `.grok` does
not exist; a mount of `<link>/.grok/x` and one of `<target>/.grok` are both refused); `aFolderCreatedAfterTheRootsWereBuiltIsComparedAsItIsNow`
(the protected roots are built while a folder is absent; it is then created as a link to another folder; a mount of that other folder
is refused at the next call, which proves the roots are resolved per call); `everyPathInsideAnAllowedMountIsAllowed` (for an allowed
mount and twenty paths beneath it, existing or not, `refusal` returns nil; for a path that contains a protected root it does not; the
property section 3.3.7 relies on for scratch containers and VMs); `hostLoginsAreAlwaysProtected` (`current(locations:hostHome:)` over a
temporary home holds the four login folders, and a sandboxed project at that home, or at a folder containing one of them, is refused
with the logins message) and the minimal set; `aRelocationIntoTheControlBaseIsRefused`;
`aSymlinkedClaudeDirectoryStillExemptsItsPluginMount` (a link at `~/.claude`, built in a temporary directory: `.claude` is a link to
another directory, the protected roots are built from its unresolved spelling through the struct's memberwise initializer, and the plugin
mount and its exemption are both `GitWorktreeManager.canonical` of `.claude/plugins`; read-only, it is exempt and nothing is refused;
read-write, it is refused; proves that canonical exemptions do not refuse every control turn when `~/.claude` is a link);
`aDataVolumeSpellingIsComparedAsItsFirmlinkedPath` (`comparisonForm` maps `/System/Volumes/Data/Users/x` to `/Users/x` on macOS
only); `componentsAreComparedAfterUnicodeDecomposition` (a precomposed and a decomposed `é` compare equal).

**Part D: AppStore (1 day; the landing's only `AppStore.swift` writer).**

| `Sources/NucleicCore/AppStore.swift` region | Change |
|---|---|
| `init`, directly after `DataRootFormatVersion.registerSessionsRoot` (`:4469`); the two stored declarations beside `storageLocations` (`:1611`) | set `sessionStorageLayout` and `containerMountProtection`; read or create the marker key (section 3.3.2) and pass it to the layout |
| `reconstructController`, the `SessionController(` call (`:6306`) | pass both |
| `createSession`, the `SessionController(` call (`:15228`) | pass both |
| `deleteProject`, the per-session removal (`:8223-8228`) | `sessionStorageLayout.removeHomes(sessionID:)` after the session directory's removal |
| `deleteSession(_ id:)` (`:17925-17928`) | the same |
| `hydrangeaLaneNativeTranscript` (`:26524-26532`) | the Codex branch uses `await controller.containedCodexRolloutPath()` in place of the `live` computation |
| `loadSessions(deferringStartupMaintenance:)`, directly before the call `await repairRelocatedSessionTranscriptPaths()` (`:4929`, R1's) | one call to part K's scan (section 3.4), in a detached task that is awaited |

Not changed: the transfer destination (`resolveTransferPayloadDestinations`, H2-D5), the transfer discard (`discardTransferredSession`,
`:28657` at `f21ac7ec7`) and the failed create (`createSession`, `:15257`), which leave any shared home in place (H2-D54), the other
readers of the session directory that step 0 added to section 3.2.2, disk accounting. Tests (new `Tests/NucleicCoreTests/AppStoreSessionHomeTests.swift`): `deletingAChatRemovesItsSharedHome`,
`deletingAProjectRemovesItsChatsSharedHomes`, `anotherChatsSharedHomeSurvivesADeletion`, `theLaneIgnoresARolloutOutsideTheHome`,
`theLinkScanRunsOnceBeforeSessionRowsAreRead` (section 3.3.14).

**Part E: cut** (H2-D33). The letter is not reused, so the later parts keep their names.

**Part F: the Claude hook's transcript path (0.5 day; hydrangea plugin, internal).**

| File | Region |
|---|---|
| `hydrangea/Plugins/HydrangeaPluginClaude/ClaudeCodeBackend.swift` | one `private var stepConfigHome: String?`; in `runLoop`, where `stepTracker = ClaudeStepBoundary.Tracker()` is set (`:1061-1063`), set it from the run's container `CLAUDE_CONFIG_DIR` or the host rule; `handleStepHook` (`:1651-1667`): rebuild the call with `HookCall`'s existing initializer and `transcriptPath` nil when it is not lexically inside `stepConfigHome` |
| `hydrangea/Tests/HydrangeaPluginClaudeTests/ClaudeStepHookPathTests.swift` | new file |

The lexical rule is written in the plugin (which cannot import NucleicCore) with the same definition as `isLexicallyInside`. Tests:
`aPathInsideTheConfigHomeIsKept`, `aPathOutsideIsDropped`, `dotDotComponentsAreDropped`, `aHostRunUsesTheHostConfigHome`.

**Part G: the migration module test (1.75 days).**

| File | Region |
|---|---|
| `Tests/NucleicCoreTests/SessionHomeLayoutMigrationTests.swift` | new file |

A fixture sessions root in the pre-H2 layout holds: a control session with a session-directory home (a Claude native transcript and a
Codex `.codex/sessions` rollout); a per-session session; an archived control session (`<id>.tar.gz` holding `<id>/claude-home/…`, made
with the real `tar`); a session directory with no row; a pre-planted `.control-homes/<id>` for the first control session; a
`.control-homes` entry for no session; archiver leftovers in the private work directory; a forged *shared* marker in the first control
session's directory and a non-file `.home-zone` in the per-session session's directory. Steps: `prepareHome` for each session;
`restoreForHydration` of the archived one with mutations off and on, then `prepareHome`; compress of a moved session and its restore;
a simulated downgrade (a fresh session-directory home beside a moved one) and HS11; `removeHomes`; the orphan inventory scan; a second
full run; a third run under a new marker key (the lost-key case). Assertions: moved homes keep identity and bytes; the planted
directory is in the set-aside area and was never used; both planted markers were removed and noted; under the new key every moved
home is set aside with its bytes and a fresh one made; nothing is deleted except by `removeHomes`; the orphan inventory never
touches the shared area; the archive of a moved session holds the marker and no home; `outside/` is untouched; only
closed-vocabulary log lines. Runs on macOS and Linux.

**Part K: the data-root part, the format bump and the one-time scan (1.25 days: bump 0.25, scan 1.0).** Starts with part A; needs
nothing from it. The scan's single call is part D's.

| File | Region |
|---|---|
| `Sources/NucleicCore/DataRootFormatVersion.swift` | the doc comment and value of `currentVersion` only (`:24-29`): section 3.3.13 |
| `Sources/NucleicCore/SessionRootLinkScan.swift` | new file: every declaration of section 3.4's `SessionRootLinkScan` block, the POSIX implementation and the Windows branch |
| `Tests/NucleicCoreTests/DataRootFormatVersionTests.swift` | appended cases only: `testABuildThatKnowsOnlyVersionOneOpensAnH2RootReadOnly`, `testTheFormatVersionIsTwo` |
| `Tests/NucleicCoreTests/SessionRootLinkScanTests.swift` | new file: the tests of section 3.3.14 |
| `Tests/NucleicCoreTests/DataRootReadOnlyModeTests.swift`, `SessionTranscriptPathRepairTests.swift` | no edit; re-run. Afterwards they must still assert what they assert today: the first that a root stamped above `currentVersion` (999, and the comparison at `:68`) opens read-only and refuses writes, the second (`:780`, `currentVersion + 1`) that R1's repair is skipped in a read-only root |

Consumes: H1-0's `SessionFileOpen` (`readRegularFile`, `writeNewFile`), `SessionStorageWorkDirectory.randomName()`,
`DataRootFormatVersion.Verdict`, `NucleicLogSink`, `HydrangeaLogSink`. Provides: the scan and the bump. Must not touch anything else;
in particular it does not edit `AppStore.swift` (part D makes the call), `NucleicPaths.swift` (the record's path is built from the
data root URL the caller passes) or any file of R1. Its tests are the ones named in sections 3.3.13 and 3.3.14. It runs on macOS and
Linux; the Windows branch is read, not compiled.

**Freeze (supervisor, 0.5 day):** section 3.4 verbatim; tables HS, HP and HC; the five `HomeRefusal` cases; the marker's format and
signed message (section 3.3.2); the scan's declarations and the record's name and shape (section 3.3.14).

**Integration (1.5 days):** one macOS build; root `make test`; the hydrangea package suite for `HydrangeaPluginClaude`, with the
transcript and transfer suites as regression (no `hydrangea/Sources` file changes in H2); the Linux compile of NucleicCore and parts
A's, G's and K's
suites on Linux in a scratch container. Windows cannot be compiled here: the builder reads every `#if os(Windows)` branch of part A
and records that. The builder also records the agent versions in the image the build uses and, for a Codex newer than 0.167.0,
re-reads its stale-path fallback (section 3.3.11), and confirms that H2-G0 and H3 landing 1's part G are in the tree (section 3.6).

#### 3.5.2 Landing 2: housekeeping

Dispatched after landing 1's review. Its freeze (supervisor, inside its estimate) covers the two layout extensions and part I's report
field below.

**Part H: archiver (2 days).**

| File | Region |
|---|---|
| `Sources/NucleicCore/SessionStorageArchiver.swift` | the type doc (`:14-20`); `isExcludedArchiveMember` (`:102-110`): `<id>/.home-superseded-*/` members follow the same exclusions as `<id>/claude-home/`; the prune functions (`:188-306`): the session-directory home as today plus the shared home through `pruneSharedHomeRuntime`; the member walk's exclusion (`:562-563`) for older copies |
| `Sources/NucleicCore/SessionStorageArchiver+Transaction.swift` | the archive-listing check (about `:473`) for older copies; doc only: compress never includes a shared home |
| `Sources/NucleicCore/SessionStorageLayout.swift` | a new extension at the end of the file: `func pruneSharedHomeRuntime(sessionID: SessionID) -> Int`, removing the same `.codex` runtime paths in the shared home through `SessionTreeRemoval` |
| `Tests/NucleicCoreTests/SessionStorageArchiver*Tests.swift` | appended cases |

A shared home is guest-visible even while its own session is idle, so its prune never uses a path removal. Tests:
`pruneRemovesRuntimeInBothHomes`, `pruneNeverFollowsALinkInTheSharedHome`, `olderCopiesAreArchivedWithTheHomesExclusions`,
`compressNeverIncludesTheSharedHome`.

**Part I: the orphan report (1.25 days).**

| File | Region |
|---|---|
| `Sources/NucleicCore/SessionOrphanInventory.swift` | `Report` (`:83-94`): a field `sharedHomesWithoutChat: [String]` and a count of set-aside entries; `scan(roots:ownership:)` (`:109`): an `lstat`-only listing of the shared area, the set-aside area counted through the layout's
descriptor on it (section 3.3.5); `inspectDirectory` (`:194-220`): `.home-superseded-*` counts as native history, `.home-zone` is ignored |
| `Sources/NucleicCore/AppStore+SessionOrphanInventory.swift` | pass the shared area to the scan; the log line |
| `Tests/NucleicCoreTests/SessionOrphanInventoryTests.swift` | appended cases |

Nothing is moved or removed. The report also covers a shared home that the transfer discard left behind (H2-D54). Tests:
`sharedHomesWithoutAChatAreReportedOnly`, `anOlderCopyCountsAsNativeHistory`, `theMarkerIsNotOtherContent`.

**Part J: "Prepare chats for an older build" (1 day).**

| File | Region |
|---|---|
| `Sources/NucleicCore/AppStore+SessionHomes.swift` | new file: `func prepareControlHomesForOlderBuild() async -> Int` |
| `Sources/NucleicCore/SessionStorageLayout.swift` | a second new extension, after part H's: `func returnHomeToSessionDirectory(sessionID: SessionID, transcriptPath: String) -> Result<Bool, ClaudeSessionHomeScrub.HomeRefusal>` |
| `Sources/NucleicApp/StorageLocationsSettings.swift` | one button under the Chat Storage row, with a confirmation that states what it does |
| `Tests/NucleicCoreTests/SessionHomeReturnTests.swift` | new file |

Rules: refused while any controller runs a turn; stops every container first (`ContainerWorkspaceManager.stopAllForRelocation()`), so
no guest holds a handle in a shared home; for each chat with a row whose authenticated marker is moving or shared and whose shared
home is a real directory, renames the shared home to the session-directory home without replacing (an existing session-directory home is left and
the chat skipped, logged), syncs, then removes the marker. Chats without a row are never touched, so a deleted chat's home is not
brought back. Message: "<n> chats were prepared for an older Nucleic build. The next turn in this build moves them back." A crash
between the rename and the marker removal leaves row HS12, which moves the home back at the next H2 turn. This deliberately brings a
container-written tree into the session directory, by the user's action, with containers stopped; an older build would mount the whole
root anyway. With the format bump (section 3.3.13) an older build that knows the guard opens read-only whatever this action did (it
refuses the user's messages; one without H2-G0 still runs its unchecked turns, which this action neither helps nor causes), so
the action serves a build older than the guard and a user who lowers `format-version.json` by hand; its confirmation says so
(H2-D46), and whether it stays in H2 is the supervisor's call after landing 1 (it costs 1.0 day). Tests: `onlyChatsWithARowAreReturned`, `anExistingSessionDirectoryHomeIsLeft`, `aCrashBeforeTheMarkerRemovalMovesBack`.

Parts H and J both append to `SessionStorageLayout.swift`: H's extension first, J's after it; neither edits part A's text.

**Integration (0.75 day):** as landing 1.

### 3.6 Order

The order of all slices is the owner's of 2026-11-16 (section 1): H1-0, H3 landing 1, H2 landing 1 and 2, H3 landing 2 with the rest
of H1, then H1b. H2's own steps:

1. H1-0 and item R1 are committed (`0dbe9eb6d`, `d8425c3b9`, `005d82678`, 2026-11-16; sections 2 and 2A); H3 landing 1 (its own
   plan) comes next. **H2-G0** (sections 3.3.15 and 3.5.0) is built (`48790c6b7`, 2026-11-16) and ships on its own; it is in the tree
   before H2's freeze, as required. Its drill is H2-G0-O1.
2. Step 0 (carried out on 2026-11-16); the freeze of landing 1. The freeze also checks that H3 landing 1's part G
   (`ScratchContainerMounts.select`) is in the tree, since section 3.3.7's claim for scratch containers depends on it.
3. Part A and part K start together; part A is compiled and green on macOS and Linux (K needs nothing from it).
4. Parts B, C, D, F and G in parallel (D is the only `AppStore.swift` writer; B and C meet only through the frozen guard).
5. Integration, adversarial review, fix rounds, the owner's drills H2-O1 to H2-O10, H2-O11a to H2-O11d, H2-O13, H2-O14 and H2-O15.
6. Landing 2: freeze, parts H, I and J in parallel, integration, review, drill H2-O12.
7. H3 landing 2, together with the rest of H1, revised to take `SessionHomeLocation` (section 4); then H1b.

**Re-read at dispatch** (files H1-0, H2-G0 and H3 landing 1 edited): `SessionController.swift` (the Codex and Grok branches directly
below part B's home block; `syncCodexLoginBack` and `syncGrokLoginBack` call H1-0's `AgentHomeLogin`; H2-G0's seven regions (`preparedContainerSpec()`, `prepareTurn`, `refusedTurnStream()`, `sendInput`, `preparedPrewarmRunSpec()`, `refusesCheckpoint`, `finishRun`; section 3.3.15.1); H3's
`vmShareRoots`), `SessionStorageArchiver*.swift` (landing 2), `SessionStorageWorkDirectory.swift` (part A's append and its edit of the
removal walk's depth fallback).

**Adversarial review angles.**
1. A hostile agent in the shared container after H2, using the shared area, `controlBase`, the sockets and `/proc`: make the host
   read, write, remove or mount anything outside the control trust domain, or adopt a planted home. Swap entries at every fault
   point; plant links, FIFOs and files at the shared area, the set-aside area and every home name; fill the shared area with junk
   names; attack deletion, the read-backs, locate and transfer, and the reported paths. Plant markers and homes in every session
   directory **before** the update, and show any way the first H2 read trusts them.
2. Data loss: a crash at every point of table HC; an older build before, during and after; an old archive restored after a move;
   relocation; a converted project; a row in another root. Show any state in which a home's bytes become unreachable, deleted, or
   attached to the wrong session.
3. The scan and the bump (sections 3.3.13 and 3.3.14): an entry swapped between the listing and the rename (a directory for a link
   and the reverse), a FIFO, a socket, a name of 255 bytes, a root that is itself a link; show any way the scan follows a link,
   blocks, renames a real session directory, writes outside the root, or leaves a state in which no launch can complete it (and so
   repeats at every launch); and any build or test that still assumes format version 1.
4. Mount sources and their comparison (section 3.3.7): find any place in the app where a container or VM gets a host folder that
   neither the guard nor H3's part G has checked; any spelling of a protected root (a link at a parent, `/private`, the data volume,
   a folder created after the roots were built, case and normalisation) that compares as outside it; and any way a stopped removal
   or the depth fallback of the work directory's walk follows a link (section 3.3.5).

### 3.7 Tests and the owner's drills

#### 3.7.1 What the unit and migration tests prove

Without a container runtime: every row of tables HS, HP and HC; every refusal; that no unsigned or foreign marker decides; the
key's creation under concurrent callers; the no-replace rename and its `ENOTSUP` fallback under an injected race; removal, the
set-aside area and the sweep under an injected swap; the spec a turn would start (mounts, environment, refusals); the guard's table;
the reported-path rules; the migration of a real pre-H2 fixture tree, archives made with the real `tar` included; the scan's rule and
its record (links, FIFOs and files renamed without being followed or opened, directories and other names left, once per data root,
an interrupted run finished by the next); that a build that knows only format version 1 reads a version-2 root as read-only; and
(H2-G0's tests) that a build carrying H2-G0 starts no turn, no prewarm and no container on a read-only root by any controller entry
point, and that a new entry point that bypasses the check fails a test.

#### 3.7.2 What they cannot prove

That a guest process holding a handle inside a moved or removed directory loses access (virtiofs may keep handles by inode;
unverified); that a running chat survives the upgrade; that a shared-area mount source with a leading dot under a path with spaces works
on every engine (it does for the sessions root today, so it is likely); the Windows branch (no Windows leg); the agents' behaviour
after a move (established from source for Codex 0.167.0 only; the installed version is not fixed); two real app processes racing on
one session (the test uses two threads); a real volume without `RENAME_EXCL` (the test injects `ENOTSUP`); and what a shipped older
build without H2-G0 does on a version-2 root (step 0 read this tip's code, not the shipped builds'; drill H2-O14).

#### 3.7.3 The owner's drills (a Mac with control chats and the container service)

- **H2-O1, upgrade.** Install the H2 build on a Mac with existing control chats. In a control chat, `echo $HOME` ends in
  `/.control-homes/<id>`, `ls -a "<root>"` shows only `.control-homes` (the directory itself exists in the guest as the mount's
  parent), and `ls "<root>/<another chat id>"` fails with "No such file or directory": the other sessions' directories are absent.
  Resume an old Claude control chat and ask about an earlier turn: it remembers. The log shows `moved into the shared area` once for that chat.
- **H2-O2, a turn in flight at upgrade.** Quit with a Claude control chat mid-turn, install H2, relaunch. The interrupted turn recovers
  as it does today; the home moved exactly once; `--resume` continues the same native session (no second `projects/*.jsonl` for a new
  session id). Repeat with a Codex control chat: the same thread id resumes.
- **H2-O3, both builds at once** (the exposure the bump leaves, section 3.3.13). Start an older channel that has the guard and leave
  it running; then launch the H2 channel (its first launch stamps format version 2, drill H2-O14). Send a turn in one control chat
  from each. Record what each agent sees: the still-running older build's agent lists the whole root, the shared area included. This
  is the evidence for what section 3.3.13 says stays exposed. Then send a turn in the H2 build in a chat the older build ran:
  `set aside an older copy in the session directory`.
- **H2-O4, pre-planted homes.** Before installing H2, from a control chat on the older build:
  `mkdir -p "<root>/.control-homes/<other chat id>" && echo planted > "<root>/.control-homes/<other chat id>/CLAUDE.md"
  && printf '{"state":"shared-control","version":1}\n' > "<root>/<other chat id>/.home-zone"`, and for a third chat
  `printf x > "<root>/<third chat id>/.home-zone"`. After the upgrade, both chats run and keep their memory. The log shows
  `removed a home record that no Nucleic build wrote` for each, and, for the other chat, `set aside an entry in the shared area that
  this session did not put there`; the planted `CLAUDE.md` is under `.control-homes/.superseded/`.
- **H2-O5, a hostile sibling** (the draft's sixth drill, fixed: `ln -sfn` onto an existing real directory creates the link inside it,
  so the drill tested nothing). From control chat A:
  `mv "$(dirname "$HOME")/<chat B id>" "$(dirname "$HOME")/<chat B id>.x" && ln -s "/Users/<you>" "$(dirname "$HOME")/<chat B id>"`.
  At chat B's next turn the log shows `set aside an entry in the shared area that this session did not put there`, then
  `the home recorded in the shared area was gone; made a fresh one`; chat B runs; nothing in `/Users/<you>` changed. Also from chat A,
  `ln -s ~/.zshrc "<root>/<chat B id>/transcript.jsonl"` fails with "No such file or directory".
- **H2-O6, guard.** Add a sandboxed project rooted at your home folder and send a turn: the refusal message, no container. Try to move
  Chat Storage into `~/.nucleic/control/x`: the relocation refuses.
- **H2-O7, archived chat.** With archive mutations on, open a control chat that was archived before H2: it opens; its next turn logs the
  move.
- **H2-O8, downgrade.** Quit every build, edit `<data root>/format-version.json` to version 1 (without that edit the older build opens
  read-only, drill H2-O14), start the older build alone and run one turn in a moved control chat (a fresh home, no memory, nothing
  deleted). Quit it, return to H2 (its launch stamps 2 again) and send a turn: `set aside an older copy in the session directory`, and `<root>/<id>/.home-superseded-*` exists.
- **H2-O9, a project converted into control.** Convert a sandboxed non-control project with an existing chat into control and send a
  turn in that chat: the move line, and the chat remembers.
- **H2-O10, relocation.** R1 (section 3.2.3) must be in the build. Move Chat Storage to another volume and relaunch: the log shows
  R1's `Session storage path repair: … rebased onto the registered root` line, and an older control chat opens. Create a new control
  chat and send two turns in each: `$HOME` is under the new location's shared area, and the older chat's first turn logs `moved into
  the shared area` under the new root.
- **H2-O11, homes that record their own path**, one drill per agent; each needs a real move and a resume (section 3.3.11).
  - **H2-O11a, Codex.** Before installing H2, run `codex --version` inside the shared control container and note it (0.167.0 in the
    image of 2026-11-09; a newer one after "Check for updates" or a rebuilt image). If it is newer than 0.167.0, have the stale-path
    fallback re-read at that version's tag first (section 3.3.11). After the first H2 turn moves a Codex control chat's home, resume
    it: the same thread id continues with its history; Codex's own log shows its stale-path fallback once (`stale_db_path`) and not
    again at the next turn, because its state database was repaired.
  - **H2-O11b, Claude** (with H2-O1 and H2-O2). Note `claude --version`. Resume a Claude control chat after its move: `--resume`
    continues the same `projects/<dir>/<sid>.jsonl` and no second session file appears. In a chat that had a plugin installed from
    inside its home, confirm that the plugin is missing after the move and that reinstalling it works.
  - **H2-O11c, Grok.** No Grok control chat exists on the owner's Mac, so make one: on the older build, create a Grok control chat
    and run two turns; note `grok --version`; install H2 and send a third. Expected: Grok resumes the same session id (`--resume <id>`)
    and remembers the first two turns. Otherwise record what Grok prints and decide by section 3.3.11's rule.
  - **H2-O11d, ACP agents.** The same with every containerized ACP agent the owner uses, if one keeps state in its home.
- **H2-O12, landing 2.** Delete a control chat and confirm that its shared home and set-aside entries are gone. Use "Prepare chats for an
  older build", start a build older than the guard (or edit `format-version.json` to version 1 and start an older build), and confirm
  that a prepared chat remembers. If a Windows PC with WSL is available: a control
  chat's `$HOME` is under the shared area, `ls -a` of the root shows only `.control-homes`, and another chat's directory is absent.
- **H2-O13, a lost marker key** (landing 1). With a control chat already moved and remembering an earlier turn, quit the app and move
  `<data root>/Secrets/session-home-marker.key` out of `Secrets` (keep it). Relaunch and send a turn in that chat: the log shows
  `removed a home record that no Nucleic build wrote` and `set aside an entry in the shared area that this session did not put there`,
  the chat runs with a fresh home and does not remember, its transcript is unchanged, and the old home is under
  `.control-homes/.superseded/<id>-*`. Then do the manual recovery of section 3.3.2 (quit, remove the fresh shared home, rename the
  set-aside copy to `<root>/<id>/claude-home`, relaunch): the next turn logs `moved into the shared area` and the chat remembers.
  Record how long the recovery took; it decides whether open point 8 needs a settings action.
- **H2-O14, the format bump** (landing 1, section 3.3.13). A Mac with an older channel that has the guard and the H2 build.
  1. Quit every build; `cat "<data root>/format-version.json"` shows version 1 (or no file).
  2. Launch the older build and leave it running (it stands for "a build already running at the first H2 launch").
  3. Launch the H2 build: the file now shows `"version" : 2` and the H2 build's description in `writtenBy`.
  4. In the still-running older build send a turn in a control chat; it runs, and in it `ls -a "<root>"` lists session directories.
     Record this: it is the exposure the bump does not close.
  5. Quit the older build and start it again: it shows "This data was last written by a newer Nucleic (<H2 build>); this build will
     not modify it.", lists the chats, refuses to send a message, and starts no container while nothing else asks it to;
     `format-version.json` is unchanged.
  6. **An interrupted Orchestra run** (from step 0). Quit the older build. In the H2 build start an Orchestra run in a control chat
     and quit the H2 build while a worker runs. Launch the older build (which has the guard) alone. Record whether its supervisor
     recovery starts a turn and a container, and, if it does, whether `ls -a "<root>"` in that turn lists session directories. For a
     build without H2-G0, section 3.3.13 expects yes; for a build with H2-G0, no (drill H2-G0-O1).
  7. The H2 build is unaffected (writable, turns run). Read the release-notes text of section 3.3.13 against what steps 3 to 6 showed.
- **H2-O15, the one-time scan** (landing 1, section 3.3.14). Quit every build and, with three chat ids A, B and C in `<root>` (each
  holding a transcript), run: `mv "<root>/A" "<root>/A.x" && ln -s "/Users/<you>/Documents" "<root>/A"`; `mv "<root>/B" "<root>/B.x" &&
  mkfifo "<root>/B"`; and `ln -s "/Users/<you>/Documents" "<root>/not-a-chat"`. Note the listing and modification time of
  `/Users/<you>/Documents`. Launch the H2 build:
  1. `ls -a "<root>"` shows `.not-a-session-A-<ms>-<hex>` (still a link) and `.not-a-session-B-<ms>-<hex>` (still a FIFO), where
     `A` and `B` stand for the full ids; `A.x`, `B.x`, C's directory and `not-a-chat` (a link at a name that is not a session id) are
     unchanged; `<data root>/sessions-link-scan-v1.json` exists with `"examined"` and `"renamed": 2`.
  2. The log has one line `renamed aside 2 entries named like a session that were links or not directories`, with the tags of A and
     B and no path. `/Users/<you>/Documents` is unchanged. The launch did not hang on the FIFO.
  3. Chat C works. Chats A and B are missing from the sidebar after a click (or at launch), and after the integrity scan
     `<root>/.quarantine/<A>.json` and `<B>.json` hold `noStorage: neither a directory nor an archive`.
  4. Plant a new link at C's name after the launch, quit and relaunch: nothing is renamed (the scan does not run again).
  5. Recovery by hand: quit, rename `A.x` back to `A`, delete `<root>/.quarantine/<A>.json`, relaunch: chat A opens.
  Record how long step 5 took; it decides whether landing 1 needs a notice for such a chat (open point 18).

### 3.8 Security analysis after H2

**An agent in the shared container** can write `controlBase`, the shared area (every control session's home and the set-aside area),
and the relayed sockets. The host operations it can still influence:

| Host operation | After H2 | Closed by |
|---|---|---|
| Turn setup of every control session, inside that session's home | path steps re-checked by E1, guarded by H1-0 | the rest of H1 |
| Codex and Grok read-backs from a sibling's home | H1-0's guarded read; the content can be forged | vault E2 |
| Locate, undo, transfer and lane reads of a sibling's native transcript | lexical locate, no link followed at the home's own name; links further inside still followed by the readers; the lane's Codex path refused when a link sits on it at check time, but a link swapped in before the read is followed (section 3.3.8) | the rest of H1, H1b |
| The plugin's MCP and step-hook files with approval tokens in siblings' homes | readable by every control sibling | H1b; decision H2-D42 (one shared area for every backend family) |
| `prepareHome` on a sibling | planted entries set aside, never adopted; the set-aside area addressed by descriptor | H2 |
| Deletion of a control chat | rename out of the shared area, descriptor-relative removal, the sweep descriptor-relative too | H2 (POSIX); on Windows path-based, the rest of H1 |
| Host `git` in `controlBase` repositories | unchanged | H3 (its own plan, section 1) |
| Siblings' `/proc/*/environ` | unchanged | tenancy and vault work |

It cannot reach any session directory (transcripts, side files, markers, older copies), archives, the quarantine index and integrity
cache, any per-session home, other projects' data, or the data root (the marker key included). That holds for the containers and VMs
its turns can start too: a scratch container gets only its parent's mount roots (H3 landing 1's part G, a dependency of this claim),
and a session VM shares only folders the guard has checked (section 3.3.7). It cannot reach the archiver's work directory except
through a tree it may still hold open while H2 removes it there (section 3.3.5), which the descriptor-relative removal and the sweep,
whose depth fallback part A replaces, never follow out of. State planted before the update persists as section 3.3.9 lists.

**Mounts H2 does not check.** Leased workspaces that this Mac serves to a peer, the runner daemon `hydrangead` on a runner host, and
the macOS VM engine's provisioning shares choose their sources outside `containerSpec` (section 3.3.7). None takes a source from a
project, a session or an agent, so none is a way for an agent to name a protected folder; but H2 makes no claim about them.

**An agent in a per-session container** can write its own home, the project root and the worktree base, as before. The host operations
on what it writes: turn setup in its home (the rest of H1); the read-backs (E2); the archiver's walk and prune of its home (the rest of
H1); removal of its session directory with its home inside (the rest of H1); transfer and lane reads of its native transcript (H1b). A
per-session container can no longer be created on a session directory a sibling swapped (H1 critic M3), because no container can write a
session directory; one swapped for a link before the update is refused at preliminary step 2 and stays refused (section 3.3.9).

**An older build running at the same time**, one that was already running at H2's first launch or is older than the guard, can do
everything it does today (section 3.3.9). An older build that knows the guard and is launched afterwards is read-only (section 3.3.13):
with H2-G0 it starts nothing; without it, its turns started by an interrupted Orchestra run, Monitor and Obsidian events, mesh messages,
standby requests and some user actions run as today, each in a shared container that mounts the whole sessions root, so for the length
of such a turn its agent can do everything section 1's table lists for the shared container before H2.

### 3.9 Hand-built session paths that remain after H2

After H2 the layout type is the only code that derives, prepares, moves or removes a session **home**. These sites still build a
session directory, an archive or a home path by hand; moving them into the layout would be churn with no security value, because no
container can write a session directory after H2:

Lines are those of `f21ac7ec7` (step 0); the 2026-11-15 lines are in brackets where they differ.

| Site | Builds | Taken by |
|---|---|---|
| `AppStore.swift:15105-15107` [15073-15075] (`createSession`) | `<transcriptsDir>/<id>/transcript.jsonl` | stays |
| `AppStore.swift:5617` [5611], `:20572` [20506] | the session directory from the transcript (`restoreForHydration`, `DataRootFormatVersion.verdict(forSessionDirectory:)`) | stays |
| `AppStore.swift:14780` (`workerTokenTally`), `:14855` (`workerLockEvents`), `:29676` (`transcriptEvents`), `:29742` (`transcriptSource`) | the session directory as the transcript's parent | stays |
| `AppStore.swift:19321`, `:19379`, `:19425`, `:19637` [19289, 19347, 19393, 19571] | the storage sweeps' session directory and the slim marker | stays; landing 2 changes the prune they call |
| `AppStore+SessionStorageIntegrity.swift:68`, `:237`, `:286` [269], `:330` | integrity candidates | stays |
| `SessionStorageArchiver.swift:190` [179] (`archiveURL`), `:294` [283] (`<dir>/claude-home`) | the archive; the prune's home | stays; `:294` changes in landing 2 |
| `SessionStorageArchiver.isExcludedArchiveMember` | `<id>/claude-home/` members | stays (archive format) |
| `SessionStorageWorkDirectory.swift:731-743` [226] (`orphanedUnpack`) | `<root>/<id>.tar.gz` | stays |
| `AppStore.swift:8255-8259` [8223-8228], `:17957-17960` [17925-17928] | `<transcriptsDir>/<id>` removed by path | the rest of H1 (descriptor-relative removal) |
| `AppStore.swift:15257` (`createSession`, no plugin), `:28657` (`discardTransferredSession`) | `<transcriptsDir>/<id>` removed by path; a shared home is left in place (H2-D54) | the rest of H1 (descriptor-relative removal); landing 2's report for a shared home left behind |
| `AppStore.swift:28596-28599` [28527-28543] | the arriving native transcript under `<root>/<id>/claude-home/projects` | stays by design (H2-D5) |
| hydrangea `SessionTransferImporter.swift:482-558`, `HydrangeaSessionResuscitator.swift:413-415`, `:722-788` | the importer's and resuscitator's writes by path | H1b |
| `SessionOrphanInventory.swift:215` | `claude-home` as native history | landing 2 |
| `ClaudeSessionHomeScrub.homePath(transcriptPath:)` | the session-directory home | stays as the rule behind the transcript form of `verifiedHome`; no production caller |

### 3.10 Size

| Step | Eng-days |
|---|---|
| Step 0 (carried out 2026-11-16) and the freeze | 0.75 |
| A layout type, marker signature and key, Windows branch, removal and the work directory's depth fallback, tests | 5.0 |
| B turn setup, locate, read-backs, reported paths, VM share roots in the guard, the refused-home rig | 2.75 |
| C mount guard (resolved per call) and relocation check | 1.75 |
| D AppStore | 1.0 |
| F Claude hook path (plugin) | 0.5 |
| G migration module test | 1.75 |
| K the one-time scan of the sessions root, with part D's call and its test (code and Windows branch 0.5, tests 0.5) | 1.0 |
| K the format bump (the constant and its comment, two tests, the release-note text) | 0.25 |
| Integration (macOS, Linux) | 1.5 |
| Adversarial review and two fix rounds (4.0, plus 0.25 for review angle 3, the scan and the bump, plus 0.25 for angle 4, mounts and removal) | 4.5 |
| **Landing 1** | **20.75** (14.75 of writing and freeze) |
| H archiver | 2.0 |
| I orphan report | 1.25 |
| J settings action | 1.0 |
| Integration | 0.75 |
| Review and one fix round | 2.0 |
| **Landing 2** | **7.0** (4.25 of writing) |
| **H2** | **27.75** |
| H2-G0, before H2 and outside both landings (code 0.25, tests 0.5, review and a fix round 0.25) | 1.0 |
| **H2 and H2-G0** | **28.75** |

**How step 0 changed it (2026-11-16).** Part B grows by 0.25 (the five tests of `RefusedHomeRig` re-triggered and one appended, the
VM share roots passed to the guard with its test, the host-run tool test). Part C grows by 0.25 (both sides resolved per call through
the longest existing prefix, and three tests: an absent root, a folder created later, the containment property). Review grows by 0.25
for angle 4. Part A is unchanged at 5.0: its 0.25 for "the descriptor-relative sweep" (second critic, S6) is no longer needed for the
sweep, which H1-0 built that way, and pays instead for replacing the walk's depth fallback, which `SessionTreeRemoval` now reuses
rather than duplicating. Parts D and K are unchanged: step 0's new inventory sites need no edit (H2-D54), and the third test file that
names `DataRootFormatVersion` needs none either. Landing 1: 20.0 + 0.25 + 0.25 + 0.25 = 20.75, that is
0.75 + 5.0 + 2.75 + 1.75 + 1.0 + 0.5 + 1.75 + 1.0 + 0.25 + 1.5 + 4.5. Writing: 14.25 + 0.25 + 0.25 = 14.75 (landing 1 less integration
and review: 20.75 − 1.5 − 4.5). Landing 2 is unchanged at 7.0. H2: 20.75 + 7.0 = 27.75. H2-G0 is its own item, like R1, outside both
landings: 1.0; with it, 28.75. The build-time version check of section 3.3.11 is inside integration's 1.5.

**How the owner's answers of 2026-11-16 changed it.** The owner's question H2-Q7 priced the scan at "about 0.5 day; not in the
estimate". That figure was the scan's code alone; designed to this document's depth (the rule, its Windows branch, fifteen named
tests in the scan's own file, part D's call and its test, a drill) the scan is 0.5 + 0.5 = 1.0. The bump, undecided until then, was not in the estimate
either: the constant and comment, two tests and the release-note text are 0.25. Review grows by 0.25 for the angle that attacks the
scan and the bump. H2-Q5's answer removes a flag from part C and costs nothing. Landing 1: 18.5 + 1.0 + 0.25 + 0.25 = 20.0, that is
0.75 + 5.0 + 2.5 + 1.5 + 1.0 + 0.5 + 1.75 + 1.0 + 0.25 + 1.5 + 4.25. Writing: 13.0 + 1.0 + 0.25 = 14.25. Landing 2 is unchanged at 7.0
(part J's use shrinks, H2-D46, but its cost stays until the supervisor decides). H2: 20.0 + 7.0 = 27.0. Item R1 and H3 are not in
these numbers (R1's own design is 2 engineer-days).

**How the second critic's items changed it.** Before them landing 1 was 17.0 (part E included). Part E is cut: −0.5. Part A grows from
3.5 to 5.0: +0.5 for the signed marker and the key's creation (M1, the critic's own figure), +0.25 for the HS8 split, the set-aside area
by descriptor, the set-aside of a non-directory at the session-directory home and the `ENOTSUP` fallback (M2, M3, S1, S2), +0.25 for the
link-free walk of a reported path (S5), +0.25 for the descriptor-relative sweep (S6), and +0.25 for the tests that belong to none of
those (two layouts at once, the key race, the lost key). Part C grows from 1.25 to 1.5 for canonical exemptions, the read-only plugin
exemption and the comparison rule with its tests (S3). Part G grows from 1.5 to 1.75 for the planted-marker fixture and the lost-key run.
Landing 1: 17.0 − 0.5 + 1.5 + 0.25 + 0.25 = 18.5, that is 0.75 + 5.0 + 2.5 + 1.5 + 1.0 + 0.5 + 1.75 + 1.5 + 4.0. Writing: parts A to G
(without E) 5.0 + 2.5 + 1.5 + 1.0 + 0.5 + 1.75 = 12.25, plus step 0 and the freeze, 13.0. Landing 2 is unchanged at 7.0 (its contact with
the changes, part J's authenticated marker and part I's count through the set-aside descriptor, is a line each). H2: 18.5 + 7.0 = 25.5.
The second critic's figure, with part E still in and only M1 costed, was 17.5 and 24.5.

**Against the earlier numbers.** The draft estimated 15.5 days and itself expected 25 to 30 once reviewed. The first critic estimated
about 9 days of writing and 15 to 18 with review for the security landing, and about 5 of writing and 8 to 10 with review for the
housekeeping (23 to 28 in all). This breakdown's landing 1 is larger in writing than that critic's (12.25 days for parts A to G against
9: the plugin's hook path, a fully specified Windows branch, the signed marker and its key, the marker's identity check and the removal
algorithm) and slightly above that critic's range with review. Landing 2 is smaller than the critic's (no compression of shared homes, a
one-direction settings action). The total as it stood on 2026-11-15, 25.5, sat inside the draft's reviewed range and inside the first
critic's; with the owner's answers it was 27.0, and after step 0 it is 27.75 (28.75 with H2-G0), still inside both. On this project's
record (E1, planned at 5.5 days, took about twice that through five review rounds), growth is most likely in part B, which edits
`containerSpec` directly above H1-0's edits, and in part A's removal and marker.

### 3.11 Open points

1. **The agents after a move.** Step 0 established from source that Codex 0.167.0, the version in today's image, recovers a stale
   rollout path and repairs its database; the installed version is not pinned and can be newer (section 3.3.11). A later Codex, Grok
   (1.0.77 today; its source is not public) and the containerized ACP agents are settled only by the build-time check and drills
   H2-O11a to H2-O11d; a tool that breaks is handled by section 3.3.11's rule (H2-D53). Owner: the supervisor, at integration and after
   the drills.
2. Whether a guest's open handle survives a host rename or removal of its directory on virtiofs. H2's removal is safe either way; the
   answer decides how bad an older build's concurrent window is. The H1 critic's engine experiment stays on the list for that reason.
3. Whether every engine accepts the shared area as a mount source (a dot directory under `Application Support`, and under `%APPDATA%`
   on Windows).
4. The Windows branch is read, not compiled, until a Windows build exists.
5. Whether Foundation on Windows reports a junction as `.typeSymbolicLink`; if not, part A's Windows branch must check reparse points.
6. Item R1 (the relocation repair, sections 2A and 3.2.3, H2-D47) is committed (`005d82678`, 2026-11-16) and is not part of H2; drill
   H2-O10 needs it in the build, which every build from this branch has.
7. The items H2 depends on but does not contain: R1 (committed); H3 (host `git` in container-writable repositories, H2-D25), which lands
   its first landing before H2, and whose part G (scratch-container mounts) section 3.3.7 relies on; and H2-G0 (section 3.3.15), which
   lands before H2 and makes the bump's promise true for the builds that carry it.
8. **A lost or replaced marker key** (section 3.3.2) sets every moved control chat's home aside once and gives it a fresh one; the
   agent's own home state is lost from the chat until recovered by hand, the transcript is untouched, nothing is deleted. Proposal:
   landing 2's report (part I) lists set-aside copies per chat so the user can find them; if drill H2-O13 shows the manual recovery is
   too hard, a settings action "Restore a chat's earlier agent home" (about 1 day, not in the estimate) does the documented steps with
   containers stopped. Owner: the supervisor after drill H2-O13.
9. **A key file that exists but is unusable** (a link, a directory, a file of another length) makes every shared turn refuse
   `.homeRecord`, and the turn's message names no path. The launch log line says the key cannot be read; the recovery is to delete the
   file, which is then the lost-key case of point 8. Proposal: none in H2 beyond the log line; revisit if it is ever seen.
10. **A key planted before the update** by a project whose root or worktree base contained the data root cannot be told from a key
   another H2 channel created. Such a data root was already wholly in that agent's hands (database, every file-backed secret). Proposal:
   none in H2; the user may delete the key once after moving the project (point 8's cost).
11. **State planted before the update, or by a concurrent older build, that remains** (section 3.3.9): hooks, settings and `CLAUDE.md`
   planted into per-session homes (the owner chose the scan of H2-Q7 without its option (c)); and a session directory replaced by a
   link after part K's scan ran. Proposal: none in H2; the rest of H1's seeding rules are the place if per-session projects ever
   need it.
12. **Chat Storage on a volume other than APFS.** The `ENOTSUP` fallback of the rename is specified (H2-D34), but E1's and H1-0's
   owner and mode checks have not been checked on exFAT, msdos or network volumes, which report fixed owners and modes. Owner: the rest
   of H1, with a drill on an exFAT volume before H2 reaches the stable channel.
13. **Windows removal and set-aside** in the shared area are path-based and exposed to a racing WSL sibling (section 3.3.9; the first
   critic's S2). Owner: the rest of H1 (a Windows branch of its helper type over handles).
14. **Links inside a home on the reported-path reads**: the Codex lane's check-to-read window and any link on the Claude hook's path
   (section 3.3.8). Owner: H1b for the lane's and the plugin's reads; the rest of H1 for locate and undo.
15. **The stored Codex rollout prefix travels** in transfer manifests and checkpoint localisation (section 3.2.3; the first critic's
   S5). After a move it names `<root>/.control-homes/<id>/…`. Not a security issue once reported paths are contained, and Codex rollouts
   are not carried as payloads, but a receiving Mac stores a path that means nothing there. Owner: H1b (transfer importer and
   resuscitator), which should drop or re-base the field on arrival.
16. **Two H2 processes on one session** race without a lock (section 3.3.3): nothing is deleted, one copy may be set aside. Proposal:
   `flock(LOCK_EX)` on the session directory's descriptor around `prepareHome`, `removeHomes` and part J (about 0.25 day), if drill
   H2-O3 or a report shows two H2 channels used on one chat. H2-D36.
17. **The guard's comparison for non-ASCII components** (section 3.3.7): whether Darwin's `realpath` returns the stored spelling of
   every component, and whether a user-chosen relocation target with non-ASCII names could escape the comparison through a volume's own
   case folding. Owner: part C's author checks `realpath` on a case-insensitive APFS volume at integration; if it does not, part C
   refuses (rather than compares) a mount whose path differs from a protected root only in non-ASCII components.
18. **A chat whose session directory the scan renamed aside is missing, and the app says nothing** (section 3.3.14): its sidebar entry
   drops on click, a message sent to it is dropped, and the integrity scan's quarantine record stays after the user restores the
   directory, until the user deletes the record. Proposal: none in H2 beyond the log line; drill H2-O15 times the recovery by hand,
   and a notice for such a chat (about 0.5 day, not in the estimate) is the supervisor's call after it.
19. **Part J after the bump** (section 3.5.2, H2-D46): an older build that knows the guard opens read-only, so "Prepare chats for an
   older build" serves only a build older than the guard or a hand-lowered `format-version.json`. Owner: the supervisor, after
   landing 1; dropping it saves 1.0 day.
20. **Older builds without H2-G0 still start turns on a version-2 root** (section 3.3.13): an interrupted Orchestra run at launch,
   Monitor and Obsidian events, mesh messages and standby requests, some user actions. Nothing can change builds that exist; H2-G0
   (section 3.3.15) closes it for every build cut after it lands, and the release notes tell users to update. How many such builds a
   user still runs when H2 ships depends on how early H2-G0 lands. **Closed on the plan's side**: H2-G0 is built and committed as
   `48790c6b7` (2026-11-16); what remains is the release note (point 21).
21. **Which shipped channels contain the read-only guard** is not established: it is in `dev` and `canary` since `d060751ca`
   (2026-10-26), not in `main`, and no Beta, RC or Stable branch exists in this clone. The release-note placeholder "the first release
   with the read-only guard" needs it. Owner: the supervisor, from the release records, before the release note is written.
22. **Mounts outside the guard** (section 3.3.7): leased workspaces served to a peer, `hydrangead` on a runner host, the VM engine's
   provisioning shares. None takes a source from a project, a session or an agent. Proposal: none in H2; tenancy work revisits leases.
   Also, section 3.3.7's claim for scratch containers depends on H3 landing 1's part G; if that part slipped behind H2, the claim would
   not hold and the freeze must say so (section 3.6, step 2).
23. **A stopped home removal on a volume without `flock`** is never swept (section 3.3.5; section 2.13, point 17): the guest-seen tree
   stays in the work directory until the user removes it. Owner: the rest of H1, with point 17.
24. **A shared home left behind by a transfer discard** of a session id that had a moved home on this Mac before (section 3.2.2,
   H2-D54) is reported by landing 2's part I and never removed automatically. Proposal: none beyond the report.

## 4. The rest of H1, and H1b

### 4.1 Rest of H1

The rest of H1 makes every host operation under a session home descriptor-relative: a helper type that holds the home open and acts
only through `openat`-style calls on single components, with no link followed, no block on a special file, bounded reads, and removal
into a private trash. It covers E1's seeding and scrub, the SSH and Git files, the hook passthrough, the Codex and Grok login push and
read-back, locate and undo of native transcripts, the archiver's walk and prune of a home, and the removal of a session directory. Its
design notes and their critic's report exist as working notes; they are revised into this section before the rest of H1 is built. By
the owner's order of 2026-11-16 (section 1) it is built together with H3 landing 2, after H2.

Of H1-0's open points (section 2.13) it takes: the `.codex`/`.grok` swap, including a swap of `claude-home` and the unlink in
`prepareDirectory` (point 12); the seeding's `chmod` by path and copy loops (point 13); the directory-walk race when an archive is
created (point 14); the Codex runtime prune (point 15); the Windows branches of the app's helpers and of the work directory (point
16); volumes without `flock` (point 17); and links or swaps at directories inside a home (the home half of point 1). At the lower
priority described below, for entries planted before H2 or by an older build, it also takes the archiver's root-side names: the legacy
transient names, `.retired`, `.deleting`, the quarantine directories, index and cache (point 2), `.slim` staging (point 3),
`deleteEntry` (point 4), the quarantine move (point 5) and consuming the archive (point 6), all through the descriptor-relative
`deleteTree` and renames below.

What H2 makes unnecessary or easier there:
- **Reduced to state planted before the update or by a concurrent older build:** every item that needed a container able to write a
  session directory or the sessions root. That is the swapped-parent half of the transcript and side-file items (H1-0 closed the file's
  own name), the orphan probe's FIFO in a session directory, the quarantine index and integrity cache in the root, the diagnostic
  report's transcript read, the relocator's copy of non-home files, and the H1 critic's M3 (a per-session container created on a
  swapped session directory). After H2 no container mounts the sessions root or any session directory, so no **new** such entry can
  appear while only H2 builds run. But entries planted before the update, or by an older build running at the same time, remain after
  that build quits: a session directory replaced by a link stays a link (E1 refuses that chat's turns with `.sessionDirectory`, but
  hydration and appends go through the parent), and a FIFO or link planted in the root or a session directory stays until something
  removes it (sections 3.3.9 and 3.3.14). These items are therefore not unnecessary; the rest of H1 keeps them, at a lower
  priority, since part K's scan renames aside only what was planted before the first H2 launch, and only session-id names that are
  links or not directories. E1's re-check of the session directory stays a real check for the same reason. The engine
  experiment the H1 critic asked for no longer decides H1's order.
- **Easier:** the H1 opener takes a `SessionHomeLocation` (a parent and one entry) instead of a sessions root and a directory name, and
  its "existing only" mode maps to `existingHomes`. Removal of a shared home is already done by H2's descriptor-relative removal, which
  the rest of H1 reuses for session directories and for the archiver's `deleteTree`. The private trash the H1 critic asked for is H1-0's
  work directory, used as H2 uses it.
- **Unchanged:** everything inside a home. A shared-container agent can still plant entries in every control home, and a per-session
  agent in its own; the archiver's walk of a home (H1 critic M2-d) survives H2. Hooks and `CLAUDE.md` that control agents planted
  into per-session homes before H2 remain in those homes after it.

### 4.2 H1b

H1b covers the hydrangea side: the Claude plugin's MCP and step-hook files carrying approval-server bearer tokens (ranked first, because
every control sibling can read them), the plugins' reads of native transcripts and rollouts, the Codex plugin's live tail of the reported
rollout path, the standby lane's read of a native file, the transfer importer's and resuscitator's writes, and a `package` twin of the
helper type in the hydrangea package (owner decision "App now, package twin later"). Its notes are part of the H1 working notes and are
revised into this section before it is built.

Of H1-0's open points (section 2.13) it takes: the restore path's remaining swaps in `DurableFileReplace` (point 18); the recursive
removals on the cleanup paths of the importer and the resuscitator (point 19); the whole-file reads of up to 8 GiB in the header
rewrite and in lane staging (point 20); `nativeCut`'s whole-prefix read (point 21); whether the package's twin checks hard links (point
22); links or swaps at directories inside a home on the package's paths (the package half of point 1); the Windows branches of
`TranscriptFileOpen` and `DurableFileReplace` (point 16, with the rest of H1); and the missing test of the lane staging write (point 31); and the sparse-file cost in the snapshotter (point 32).

What H2 makes unnecessary or easier there: the importer's and resuscitator's destination (H1 inventory M8) is now a host-only session
directory that no container can write (H2-D5), so their path writes are exposed only to a concurrently running older build; the reported
Codex path and the Claude hook's path are already contained by H2, so H1b's reads start from a path known to lie inside the home.

## 5. The owner's decisions so far

On 2026-11-15, each at the recommended option:
1. **"All of H1 now."** The hardening goes before tenancy T5a, vault V4 and tenancy T5b.
2. **"H2: yes, break it down after H1"**, then re-ordered the same day to **"Stopgaps, then H2, then rest"**: H1-0, H2, the rest of H1,
   H1b. Superseded by item 8.
3. **"Keep adopting, safely read."** The app keeps adopting a refreshed Codex or Grok login from a session home, read without following
   links. Whether the content of such a login should be trusted is vault E2's question.
4. **"App now, package twin later."** The helper type lives in the app first; the hydrangea package gets its twin in H1b.

On 2026-11-16, four answers, each at the recommended option (the supervisor put H2-Q1, H2-Q5 and H2-Q7 to the owner, and the order;
item 5 was put a second time later the same day, below it):
5. **H2-Q1, "Bump in landing 1."** `DataRootFormatVersion.currentVersion` becomes 2 in landing 1, part K (section 3.3.13). Every older
   channel on that Mac that has the guard opens read-only until it ships H2; a build already running at the first H2 launch stays
   exposed until it quits.
   **Correction, recorded later on 2026-11-16 after step 0.** The owner was told that such an older build "starts no turn and no
   container"; that was not the whole truth. It refuses new messages and new chats, but it still starts turns on paths that do not
   check the verdict (an interrupted Orchestra run at launch, Monitor and Obsidian events, messages from other devices, some user
   actions), each in a shared container that mounts the whole sessions root, and what those turns say is not saved; only builds that
   carry the new item H2-G0 start nothing. In the supervisor's judgement the choice would not change, so it was first not put to the
   owner again (H2-D49): the alternatives, bumping at the stable release or not at all, stop none of those paths either and give up
   the paths the bump does stop, and H2-G0, which lands well before H2, makes the promise true for every build cut after it.
   **Asked again and kept, 2026-11-16.** The owner was then asked the question a second time, later on 2026-11-16, with the
   corrected facts in front of them: builds that already exist do not go fully read-only on a newer root (they still refuse new
   messages and new chats, and still start some automatic turns that leave no record in the chat), and builds cut from `48790c6b7`,
   which carries H2-G0, do go fully read-only and start no turn, backend process or container. Whether the format bump stays in
   H2's first landing: **"Keep it in landing 1."** The bump therefore stays in landing 1, part K (section 3.3.13), as answered
   the first time; the supervisor's judgement of H2-D49 is confirmed by the owner, not only assumed.
6. **H2-Q5, "Also the login folders."** The mount guard also refuses a sandboxed project whose folder contains this Mac's own
   `~/.claude`, `~/.codex`, `~/.grok` or `~/.ssh` (section 3.3.7).
7. **H2-Q7, "Scan for linked folders"**, the question's option (b): one `lstat` scan of the sessions root at the first H2 launch on a
   data root, recorded by a file beside `format-version.json`; hooks planted into per-session homes stay (section 3.3.14).
8. **The order of work, "First landing before H2"** for slice H3, host git hardening (its plan is
   `hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md`): H1-0, H3 landing 1, H2 landing 1 and 2, then H3 landing 2 together with
   the rest of H1, then H1b (section 1).

## 6. Questions for the owner (H2)

No question is open after 2026-11-16. The seven questions of 2026-11-15 (H2-Q1 to H2-Q7) stand as follows. H2-Q1 was answered on a
description of the bump that step 0 later showed to be incomplete; the correction is recorded with the answer (section 5, item 5), and
the supervisor judged that it does not change the choice (H2-D49). The question was put again on 2026-11-16 with the corrected facts,
and the owner kept the bump in landing 1 (section 5 has the record).

**Answered by the owner** (section 5), each at the recommended option:

| Question | Answered | Choice | Applied in |
|---|---|---|---|
| H2-Q1. Should H2 bump the data-root format so that older builds stop running turns on a Mac that has run H2? | 2026-11-16 | **Bump in landing 1** | section 3.3.13, part K |
| H2-Q5. What does the mount guard protect besides Nucleic's own data? | 2026-11-16 | **Also the login folders** | section 3.3.7, part C |
| H2-Q7. Should H2 clean up state planted before the update? | 2026-11-16 | **Scan for linked folders** (the question's option (b)) | section 3.3.14, part K |

**Decided by the supervisor on the recommendation**, not put to the owner, who may overturn any of them (section 7):

| Question | Decision | Choice |
|---|---|---|
| H2-Q2. May control sessions keep seeing each other's homes? | H2-D39 | (c): as H2 is written; untrusted sessions never run in the shared container |
| H2-Q3. After a downgrade, which copy wins? | H2-D40 | (a): the shared home wins; the older copy is set aside |
| H2-Q4. Chats whose storage lies in another root or on another volume | H2-D41 | (a): same volume works, another volume is refused with a notice |
| H2-Q6. When control containers are split by backend, should the Codex container see Claude sessions' homes? | H2-D42 | (a): one shared area for every backend family |

## 7. Supervisor decisions (H2)

Each may be overturned by the owner. The critic's must-change items M1 to M7 and its should-change list were accepted by the supervisor
on 2026-11-15; the decisions below record how this breakdown applies them and the choices made in writing it. The second critic's
must-change items M1 to M4 and should-change items S1 to S8 were accepted by the supervisor the same day; H2-D30 to H2-D38 record them,
and H2-D2, D7, D9 to D12, D14, D17, D20 and D29 are amended accordingly. On 2026-11-16 the owner answered H2-Q1, H2-Q5 and H2-Q7
(section 5); H2-D39 to H2-D42 are the supervisor's decisions on the questions not put to the owner, and H2-D43 to H2-D47 record
how the owner's answers and the relocation item R1 were applied. H2-D6, D13, D14, D24, D25, D29 and D35 are amended accordingly.
Later on 2026-11-16, H2-D48 to H2-D55 apply step 0's findings; H2-D6, D12, D14, D27, D38, D40 and D46 are amended by them, and the
amended sentences say so.

- **H2-D1. Shape.** Control homes move into a reserved area inside the sessions root; per-session homes stay in their session
  directories; migration is lazy, at turn setup; the archive format is unchanged; every H1-0 stopgap is kept (they also cover an older
  build running at the same time). Reason: one rename on one volume, homes follow "Chat Storage", and old enumerators ignore the name.
- **H2-D2. Provenance by a marker (critic M1).** The two-state marker in the session directory decides which home is real; it is written
  before and after the rename, and its *moving* state records the home's identity, which row HS6 checks. Reason: the session directory is
  the only place no container can write after H2; the identity closes the window between the rename and the second write. The marker is
  authenticated with a host key in the data root (section 3.3.2, H2-D30), because every session directory that exists at the upgrade was
  writable by old-layout containers. Without it, a marker planted before the update would decide provenance.
- **H2-D3. Set-aside locations (critic M2).** A foreign or left-behind shared home is set aside inside the shared area, never moved into a
  session directory; only a session-directory copy is set aside within its session directory. Reason: a container-built tree must not
  enter the place H2 makes host-only.
- **H2-D4. One direction (critic M6).** Only the move into the shared area is implemented; a session that leaves the shared container gets
  a fresh home and a notice (row HP2). The draft's two-way move and its drill are dropped. Reason: the reverse is unreachable from product
  code, and it would carry a sibling-written tree into an isolated container.
- **H2-D5. Transfers and resuscitation unchanged (critic M7).** Arrivals keep landing in the session-directory home; the first turn moves
  them. Reason: after H2 that location is host-only, which closes the importer's exposure without any importer change.
- **H2-D6. Two builds and Windows, stated as found (critic M3).** H2 gives no protection while an older build runs; the bump (the owner's answer to H2-Q1, section 3.3.13) makes builds launched later read-only, which
  stops every turn only in builds that carry H2-G0 (amended by H2-D48; the earlier text said it kept them from running). The
  Windows half of the critic's M3 does not hold: reconcile runs before hostd serves.
- **H2-D7. No spec-drift tripwire** (superseded by H2-D33). An earlier revision put one in `ContainerWorkspaceManager.ensureRunning` as
  part E; it is cut.
- **H2-D8. The interface (critic M4).** No `Equatable` on the layout; the fault hook, clock and random suffix are passed per instance; no
  static registry: the layout and the guard's roots reach `SessionController` through its initializer, with a derived fallback. Reason:
  closures are not `Equatable`, and statics make parallel suites interfere.
- **H2-D9. Windows branch (critic M5): the same tables over Foundation path calls**, not race-free, stated in the file, with a volume
  check before every `moveItem` and a kind check before `removeEntry`. Reason: H2 must apply on Windows (the shared container runs there),
  and there is no Windows leg to check native calls against. (An earlier reason, "no container on Windows can write a session directory",
  is true but does not cover the shared area, which a WSL sibling can write: removal and set-aside there stay exposed, section 3.3.9 and
  open point 13.)
- **H2-D10. The Linux no-replace rename is an absence check plus `renameat`**, with `beforeHomeRename` before the check. Reason: it is
  as safe as the no-replace call (H2-D34), and `renameat2` is not reliably importable from Swift's Glibc module.
- **H2-D11. No-replace rename on macOS** (`renameatx_np` with `RENAME_EXCL`) where the volume supports it; an occupied target is set
  aside and retried once, then the turn is refused. Reason: it reports an occupied target in one call. It is not needed for safety: a
  plain `renameat` can replace only an empty directory, which loses nothing (a non-empty target gives `ENOTEMPTY`, a link or file
  `ENOTDIR`), which is why the fallback of H2-D34 is acceptable.
- **H2-D12. Removal of a shared home**: a rename into a work-directory operation, then descriptor-relative removal with no entry cap; a
  stopped removal is left for the next sweep, which is descriptor-relative too. Reason: the archiver's `deleteTree` walks by path.
  (Amended by H2-D52: the removal reuses H1-0's walk, and the sweep needs no change beyond that walk's depth fallback.)
- **H2-D13. Rows outside `<registered root>/<id>`** are handled as in section 3.3.6 (decision H2-D41).
- **H2-D14. Guard scope.** Every storage location, the data root and the work directory; exemptions by exact canonical path only, taken
  from the spec's own mount strings, the plugin tree only when mounted read-only; paths compared by the rule of section 3.3.7 (`realpath`
  of the longest existing prefix on both sides at every call, as amended by H2-D51; the data-volume prefix stripped on macOS, Unicode
  decomposition, case where the platform ignores it); the session VMs' share roots checked with the mounts (H2-D50); the host login
  folders always protected (the owner's answer to H2-Q5, 2026-11-16: no setting). Reason (second critic S3): with `~/.claude` a link, a literal exemption would refuse every
  control turn.
- **H2-D15. The relocation check** covers `controlBase` and the host login folders only. Reason: the settings view has no project list;
  the turn-time guard covers sandboxed project roots.
- **H2-D16. Reported paths are contained lexically**: Codex's in the app (parts B and D), the Claude hook's in the plugin (part F,
  internal). Reason: the critic's should-change list; both are a few lines once the home's location is known.
- **H2-D17. `existingHomes`** is lexical, never resolves a link, and includes a shared home only when an authenticated marker records one.
  Reason: undo and transfer must not read a planted home.
- **H2-D18. The read-backs use the turn's own home** (`turnHomeLocation`). Reason: recomputing could pick the other location.
- **H2-D19. The stored Codex rollout path is rewritten by prefix on a move.** Reason: cheap, and it saves the lane one turn.
- **H2-D20. Untrusted markers are discarded, not refused.** A marker that does not authenticate counts as absent and is removed. Only an
  authenticated marker of another version, or a missing key, refuses. Reason: a refusal would let anything planted before the update
  lock every chat out for good.
- **H2-D21. Marker *shared*, no shared home, a session-directory home present (row HS12): that copy becomes the home again.** This departs
  from the critic, who proposed a fresh home with no adoption. Reason: the session directory is host-only after H2, so that copy was made
  by the host (or by an older build), and using it loses nothing.
- **H2-D22. No eager migration at launch.** Reason: an unmoved session-directory home is visible to no container after H2, so laziness
  costs no security; a sweep over thousands of sessions only adds crash surface.
- **H2-D23. Compression.** Shared homes are never compressed; older copies in the session directory are archived with the home's
  exclusion list (landing 2). Reason: the draft's compression question duplicated "compression is off by default", and set-aside copies
  hold native history worth keeping.
- **H2-D24. The relocation bug** (rows not rewritten when Chat Storage moves) has its own item, R1 (H2-D47). Reason: it is independent
  of H2 and strands every older chat of affected users today.
- **H2-D25. Host `git` in container-writable repositories** is out of H2 and is slice H3, with its own plan
  (`hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md`); by the owner's order of 2026-11-16 its landing 1 comes before H2. Reason: a
  separate analysis; this document says plainly that H2 does not make the shared container safe.
- **H2-D26. Two landings**: the security gain first, housekeeping second. Reason: the critic's staging; until landing 2 the only cost is
  storage (unpruned Codex runtime in shared homes, unreported orphans, older copies archived in full when compression is on).
- **H2-D27. Homes that record their own path** are settled for Claude and Codex by the fact-finding pass; the critic's pre-freeze spike is
  replaced by step 0 (the image's Codex version, Grok) and drill H2-O11. Reason: the fact-finding pass ran the spike's checks on the
  owner's Mac. (Amended by H2-D53: step 0 found that no version is pinned, settled Codex 0.167.0 from its source, and could not settle
  Grok or the ACP agents; a build-time check and drills H2-O11a to H2-O11d follow the installed version.)
- **H2-D28. The settings action** of part J replaces the draft's "move control homes back" debug action and is one-way-safe: containers
  stopped, only chats with a row, nothing replaced. Reason: the critic's housekeeping list keeps the action; this is the only form that
  cannot bring back a deleted chat's home or race a live guest.
- **H2-D29. The owner questions** were H2-Q1 to H2-Q7 (H2-Q7 added after the second critic); on 2026-11-16 three were answered by the
  owner and four decided by the supervisor (section 6). The draft's questions on where homes live
  and on compression, and its "warn and run" guard option, were not real alternatives and are dropped; its question on a home leaving the
  shared container is H2-D4.
- **H2-D30. The marker is signed (second critic M1).** HMAC-SHA256 under a 32-byte key in `<data root>/Secrets`, over a length-framed
  message holding the version, the session id and every state field (section 3.3.2); a marker that fails the check is removed and treated
  as absent; only a correctly signed marker of another version refuses. Reason: every session directory existing at the update was
  writable by old-layout containers, so an unsigned marker read at a session's first H2 turn could make H2 adopt a planted home, shut a
  chat out, or point an isolated chat's reads at the shared area. The key is a file, not a Keychain item, because channels share the data
  root but not the Keychain backend. **The alternative of keeping this state in the app's database** instead of a file would need no key
  (the database lives in the data root, outside every container). It is rejected for two reasons confirmed against the code:
  `containerSpec`, where table HS runs, is synchronous on the controller's actor (`SessionController.swift:1439`, called at `:1861`
  between flag writes that rely on nothing awaiting), while the controller reaches the store only with `await`
  (`metadataStore?.saveSession`, `SessionController.swift:2926` and others); and the marker's *moving* state must be durable before the
  rename and ordered with it by `fsync` in the same directory, which a database commit and a file rename cannot be without a two-phase
  protocol of their own. The marker also travels with the session directory into archives and restores, where a database row would need
  its own reconciliation; that third point was not weighed further, since the first two decide.
- **H2-D31. HS8 is split by identity (second critic M2).** A shared home with the marker's identity stays the home and a re-appeared
  session-directory copy becomes an older copy (HS8a); only one with another identity is foreign (HS8b). Reason: the identity exists to
  tell these two apart, and an arrival or an older build's re-seed between a crash and the next turn would otherwise put the real home
  aside.
- **H2-D32. `.superseded` is addressed only by descriptor (second critic M3).** It is opened once per operation with a no-follow,
  directory-only `openat` from the shared area's descriptor and checked with `fstat`; every rename into it and every listing of it uses
  that descriptor. Reason: it lies inside the shared container's mount, so a path-based rename or listing could be redirected by a sibling
  that swaps it for a link, writing outside the shared area.
- **H2-D33. Part E (the spec-drift tripwire) is cut (second critic S4).** Reason: its premise was false. The shared spec's mounts are not
  constant within a process: they add the project's worktree base when it lies outside `controlBase` and the host plugin tree only when it
  exists at that moment (`SessionController.swift:1694-1697`, `:1710-1712`), so the tripwire would recreate containers or fail turns that
  run today; and the fact-finding pass showed that for the sessions mount it cannot trigger after H2. With it cut, H2 edits no file under
  `hydrangea/Sources`; its only hydrangea edit is part F in the Claude plugin target. −0.5 day.
- **H2-D34. Where the no-replace rename is unsupported, an absence check plus a plain `renameat` (second critic S2).** On `ENOTSUP` or
  `EINVAL` from `renameatx_np`, and always on Linux; `EEXIST`, `ENOTEMPTY` and `ENOTDIR` mean "destination exists". Reason: Chat Storage
  can be relocated to exFAT, msdos or network volumes, where refusing would stop every control chat; and the fallback is safe, since in the
  window a sibling can at most have an empty directory replaced, losing nothing it could not already write.
- **H2-D35. State planted before the update is described as it is (second critic S1).** Sections 1, 3.3.9, 4.1 and H2-Q1 say that
  linked session directories and files planted into isolated homes remain after an older build quits; a non-directory at `claude-home`
  is renamed aside (preliminary step 6) instead of refusing every turn; the remaining clean-up is part K's one-time scan (H2-Q7,
  section 3.3.14), and planted hooks stay. Reason: the
  earlier text said the exposure ended when that build quit, which is false for persistent state.
- **H2-D36. No lock between two H2 processes in H2.** The claim is corrected to "never deletes; one copy may be set aside"
  (section 3.3.3) and a test proves it; a `flock` on the session directory is open point 16. Reason: two H2 channels on one chat at once is
  rare, nothing is lost, and a blocking lock inside the synchronous `containerSpec` needs its own design.
- **H2-D37. Marker identities are coded as decimal strings, and the signed message is length-framed.** Reason: `UInt64` values (macOS
  `st_dev` sign-extended) must not pass through a `Double`, which would make HS6 set a real home aside; and length prefixes keep the signed
  message unambiguous whatever bytes a session id holds.
- **H2-D38. Removal and reported paths, as narrowed by the second critic (S5, S6, S7).** The sweep removes leftovers descriptor-relative
  (as H1-0 built it; part A replaces only its depth fallback, H2-D52);
  the Codex lane's path is walked component by component from a descriptor on the home; the check-to-read window, the Claude hook's links
  and Windows removal are stated residuals (open points 13 and 14) owned by H1b and the rest of H1. Reason: each is a few lines where the
  descriptor machinery already exists, and the rest needs the reader itself to go through a descriptor, which is those slices' work.

Added 2026-11-16. H2-D39 to H2-D42 are the supervisor's decisions on the four questions the owner was not asked; each takes the
recommended option, and the owner may overturn any of them.
- **H2-D39. Control sessions keep sharing one trust domain (H2-Q2, option (c)).** H2 is written as it is; untrusted sessions never run
  in the shared container (tenancy rule TP2), and the backend-family split is H2-D42. Reason: it matches the tenancy plan and costs
  nothing in H2; a container per control chat is a product change well beyond H2.
- **H2-D40. After a downgrade the shared home wins (H2-Q3, option (a), row HS11).** The older build's copy is set aside in the session
  directory and kept; the user can recover what the older build added by hand from the older copy. Reason: deterministic, nothing
  deleted, and a downgrade is rare (with the format bump it needs a hand-lowered `format-version.json`, a build older than the guard,
  a build already running at H2's first launch, or, as amended by H2-D48, a turn that a guard-aware build without H2-G0 starts on an
  unchecked path); a newer-copy rule would trust modification times that the older build's agent can write.
- **H2-D41. Rows outside `<registered root>/<id>` follow section 3.3.6 (H2-Q4, option (a)).** A row in another root on the same volume
  works (its home moves by rename); one on another volume is refused for the shared container with a notice, and nothing is copied;
  the relocation bug that stranded older chats is item R1 (H2-D47). Reason: no chat that runs today is refused except the
  developer-only cross-volume case, which gets a clear message; a copy across volumes (about 1.5 days and a journal) would serve only developers.
- **H2-D42. One shared area for every backend family (H2-Q6, option (a)).** With "split control containers by backend" on
  (`SessionController.swift:1715-1722`), the Codex container can still read Claude sessions' MCP and step-hook token files. Reason: a
  sub-area per family costs about a day and a move kind in table HS, and tenancy T5 revisits which sessions share a container.

H2-D43 to H2-D46 apply the owner's answers to H2-Q1 and H2-Q7.
- **H2-D43. Part K owns the format bump and the one-time scan.** A new part K, started with part A: the scan in a new file
  `SessionRootLinkScan.swift` with its own tests, the bump in `DataRootFormatVersion.swift` and `DataRootFormatVersionTests.swift`,
  and one call that part D, the only `AppStore.swift` writer, makes. Reasons: the scan needs no layout type, so it does not wait for
  part A's 5.0 days; no region of any other part is touched; and the two are both first-launch facts of the data root, recorded
  beside `format-version.json`.
- **H2-D44. The scan only, not H2-Q7's option (c).** Hooks, `settings.json` entries and `CLAUDE.md` planted into per-session homes stay,
  as section 3.3.9 documents. The scan's rule is exact (section 3.3.14): a name that `UUID(uuidString:)` accepts with no suffix, a
  link or any non-directory, renamed by `renameat` to `.not-a-session-<id>-<UTC ms>-<8 hex>`, never opened, followed or listed.
  Reason: it is the question's option (b) as the owner chose it, and a name that is exactly a session id is the only name the host
  derives for a session directory, so a rename of just those entries cannot move anything the host uses except the planted entry.
- **H2-D45. The scan completes before it is recorded, and runs again until it does.** The record is written last, only when every
  entry was examined and every flagged entry renamed; an interrupted or failing run leaves no record and the next launch finishes
  it, with nothing rolled back; after the record exists the scan never runs again on that data root, even after a Chat Storage
  relocation. Reason: the owner asked for once per data root and never again, and a record written before the work would let one
  crash leave planted entries for good; the repeat on failure costs one listing per launch.
- **H2-D46. The bump ships with the layout change, and part J loses most of its use.** `currentVersion` becomes 2 in the same landing as
  parts A to D (section 3.3.13); the release notes carry the text given there (rewritten by H2-D48). With the bump an older build that
  knows the guard opens read-only, so the drills that need an older build to run (H2-O8, H2-O12) lower `format-version.json` by hand or use a build
  older than the guard, and part J ("Prepare chats for an older build") serves only those builds. Part J stays in landing 2 as
  specified; its confirmation says that an older build that knows the guard opens read-only; whether to keep it is the supervisor's
  call after landing 1 (open point 19, 1.0 day).

- **H2-D47. The relocation bug is item R1, outside H2.** R1 (committed in `005d82678` on 2026-11-16): a launch repair that runs in
  `loadSessions` before session rows are read, rebases a row onto `<registered root>/<session id>/<file>` only when nothing exists at
  the stored place and the session exists at the current root, rebases the stored native transcript path by root prefix (a home
  under `.control-homes/<id>` included), writes by compare-and-set, and stops the integrity scan from re-creating a missing root.
  H2 relies on the shape of the rows R1 repairs and handles the rest itself (section 3.2.3); part K's scan runs before R1 so that
  R1 never rebases a row onto a link (section 3.3.14). R1 was committed before H2's landing 1, and H2's estimate does not
  include it. Reason: it is independent of H2, and it is already committed.

Added later on 2026-11-16. H2-D48 to H2-D55 apply the findings of step 0, which the supervisor accepted as facts. Each may be
overturned by the owner.
- **H2-D48. The bump is described as it is, and a small item, H2-G0, makes it whole for builds cut from now on.** Every passage that
  said an older build "starts no turn and no container" now says what the bump stops in a build that exists (the entry points that
  call `requireWritable()`) and what it does not (the unchecked paths of section 3.3.13), and the release-note text says so. H2-G0
  (section 3.3.15) puts one verdict check at `SessionController.preparedContainerSpec()`, through which every turn start and every
  prewarm passes, the same check at the top of `prepareTurn` so that its parent-branch merge does not run either, and one more in
  `sendInput`, whose non-conversational branch calls the backend directly. It is independent of H2's
  parts and of H3, edits only `SessionController.swift` and one new test file, no line of `AppStore.swift` (as built, one guard in
  `AppStore.prepareStandbyBackend`; section 3.3.15.2), costs 1.0 day, and lands on its own as soon as it is built (built, `48790c6b7`). Reason: a check at the choke point covers every present and future caller at once, where a check
  in each of fourteen AppStore callers would miss the next one; and the earlier it ships, the more of the older builds a user still
  runs when H2 ships will carry it. Amends H2-D6, H2-D40 and H2-D46.
- **H2-D49. The owner's answer to H2-Q1 stands, with the correction recorded. CONFIRMED BY THE OWNER on 2026-11-16** (section 5,
  item 5: asked again with the corrected facts, "Keep it in landing 1"); the supervisor's judgement below is no longer only a
  judgement. Reason: with the
  corrected facts, bumping in landing 1 still stops the paths a user drives (sends, new chats) in every guard-aware older build, and
  the alternatives (bumping at the stable release, or not bumping) stop none of the unchecked paths either and give up those the bump
  stops; the new cost the owner was not told (an unchecked turn in an older build does its work without a record in the chat) exists
  only in builds without H2-G0, which H2-G0 lands early to reduce. Section 5 records the correction in plain words. The ready-made
  question this decision held ("Knowing that older builds without H2-G0 still start some automatic turns on a root H2 has stamped,
  and that such turns are not saved in the chat, do you keep the bump in landing 1, move it to the stable release, or drop it?")
  was put to the owner on 2026-11-16, in the corrected form given in section 5, and is used; the answer is in section 5.
- **H2-D50. What H2 does about each family of mounts.** The guard covers the session containers (part C, called by part B), and part B
  also passes it the session VMs' share roots. Scratch containers are covered through H3 landing 1's part G, on which this claim
  depends; H2 adds no check in `NucleicPlatformTools.swift`, so it does not duplicate or collide with part G's region. Leased
  workspaces, `hydrangead` and the VM engine's provisioning shares are out of H2 and said to be. Reason: part G already restricts
  scratch mounts to the parent's checked roots, and containment is transitive; the VM shares are two strings the controller already
  has; the families left out take no source from a project, a session or an agent.
- **H2-D51. The guard resolves both sides at every call, through the longest existing prefix.** It uses
  `GitOperationSafety.canonicalPathResolvingExistingPrefix(_:)` (`realpath(3)`), not `GitWorktreeManager.canonical` (Foundation, which
  strips `/private` and leaves a missing path unresolved), on the spec's mount sources and on protected roots kept as configured.
  Reason: a protected root absent when it was built, or a folder created later under a linked parent, must compare in its form at the
  turn; a dozen `realpath` calls per turn cost nothing. Amends H2-D14.
- **H2-D52. The work directory: reuse H1-0's walk, replace only its depth fallback.** `sweepLocked` and `sweepEntry` are already
  descriptor-relative under the operation's lock, and `SessionTreeRemoval.remove` wraps the same walk instead of adding a second one.
  Part A replaces the fallback that removes sub-trees below 16 levels by path with a rename to the top of the tree and another pass,
  and adds the `fstatat` decision after a failed open, a second pass after `ENOTEMPTY` and a fault hook. `leaveOperationForSweep`
  closes the held descriptor. Reason: the fallback's justification ("no container can write the work directory") fails for a tree a
  guest has seen; two walks would drift apart. Amends H2-D12 and H2-D38.
- **H2-D53. Agent versions are not pinned; what holds is stated per version, and checks follow the installed version.** Codex
  0.167.0's fallback is established from source; the builder re-checks a newer Codex at integration; drills H2-O11a to H2-O11d
  check each agent after a real move; a tool that breaks costs a chat's agent memory once, never its transcript or its files, and the
  supervisor then decides per tool between a release note, a pinned version and (for Codex) a rewrite of its state database, before
  landing 1 goes beyond the drilled channel. Reason: the image installs `@latest`, and "Check for updates" upgrades running
  containers. Replaces the rule "if the image's Codex lacks the fallback, landing 1 stops"; amends H2-D27.
- **H2-D54. The failed create and the transfer discard leave any shared home in place.** Neither gains a call to `removeHomes`. Reason:
  the failed create runs before any turn, so no shared home exists; a transfer discard concerns an inbound copy, and a shared home
  for the same id can only belong to that id's earlier life on this Mac, which a removal there could destroy wrongly. Landing 2's
  part I reports such a home. The other sites step 0 added to the inventory read the session directory, which does not move, and
  need no change.
- **H2-D55. Tests that step 0 found.** Part B takes `RefusedHomeRig` and its five tests (`SessionControllerTests.swift:676-809`) into
  its region and re-triggers them with an unavailable marker key, keeping what they assert, and appends a case proving the old
  trigger no longer refuses; `ClaudeSessionHomeScrubTests.swift:1118` must pass unchanged. Part A takes H1-0's two depth tests
  (`SessionStorageArchiverScratchTests.swift:1039`, `:1098`) into its region, to pass unchanged in what they assert. Part K re-runs the
  third file that names `DataRootFormatVersion` (`SessionTranscriptPathRepairTests.swift:780`) with no edit. Reason: without these,
  root `make test` turns red at part B or part A for reasons the plan did not list.
