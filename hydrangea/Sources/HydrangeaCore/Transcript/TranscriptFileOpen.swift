import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

/// How this package opens a transcript file BY PATH: the one place that decides what a directory
/// entry named `transcript.jsonl` (or an agent's native transcript, or a side file beside either)
/// may be.
///
/// Since round U1 of OPT-2.6 the rules live in ONE implementation, `DescriptorFileOpen` in
/// HydrangeaHostSafety (shared with the host app); `TranscriptFileOpen` is that type, and the package's
/// `URL` and `FileHandle` API is a `package` extension of it in that module (`DescriptorFileOpen.swift`; a
/// `package` extension of an SPI type declared here would not be visible to the package's other modules). The
/// open rule is unchanged:
///
/// The session directory is writable by code the host does not trust (a shared "control"
/// container mounts the whole sessions root read-write; a per-session container can write its
/// own agent home), so the entry can be replaced by a symbolic link to a file of the user (an
/// append through it would write agent-written JSON lines into, say, a shell start-up file), by
/// a FIFO (an open would block forever) or by a directory. Every open here therefore
///
/// - never follows a link at the file's FINAL name (`O_NOFOLLOW`, plus `O_CLOEXEC`);
/// - never blocks on a special file (`O_NONBLOCK` and `O_NOCTTY` at the open, `O_NONBLOCK` cleared
///   afterwards once the descriptor is known to be a regular file);
/// - decides "is this a regular file" by `fstat` on the DESCRIPTOR it opened, never by a look at
///   the name beforehand (a name check is a race; the descriptor cannot be swapped);
/// - when the entry is a link or anything but a regular file, FAILS: it throws a `CocoaError`
///   (`.fileReadNoSuchFile`/`.fileNoSuchFile` for a missing entry, `.fileRead/WriteNoPermission`
///   for a permission refusal, `.fileRead/WriteUnknown` otherwise) carrying the POSIX errno as its
///   underlying error (`ELOOP` for a link, `EISDIR` for a directory, `EINVAL` for another special
///   file) — the same family of error `FileHandle(forReadingFrom:)` and friends threw for an
///   unopenable file, so every caller's existing handling of "cannot open" applies unchanged.
///   Nothing is read, truncated or written through the entry, and the entry itself is left alone
///   (it is never unlinked: the app decides what to do with a tampered transcript);
/// - creates a file that does not exist with `O_CREAT | O_EXCL | O_NOFOLLOW`: `O_EXCL` makes the
///   call fail with `EEXIST` when the name is ANY existing entry, a dangling link included
///   (POSIX: with `O_CREAT | O_EXCL` a symbolic link at the name is never followed), so a link
///   planted at the name is never created through. `O_NOFOLLOW` is kept alongside as a second
///   guard; the code relies on `O_EXCL` only (what a bare `O_CREAT | O_NOFOLLOW` does with a
///   dangling link is platform detail this file does not depend on).
///
/// What this does NOT cover, said plainly:
///
/// - Only the FINAL name. A swapped intermediate directory (the session directory itself, or any
///   component above it, replaced by a link) is followed; closing that needs descriptor-relative
///   opens (`openat` from a directory descriptor), a later slice.
/// - Hard links. A hard link placed at the name is a regular file and is opened. A container can
///   only create one to a file inside its own mounts (across mounts `link` fails with `EXDEV`), so
///   it reaches nothing it could not already write.
/// - Swaps between two calls that each use a path. Each open here is safe on its own; a caller
///   that opens a name twice, or opens it and later renames or links it by path, can see a
///   different entry the second time. `DurableFileReplace` lists what remains on the restore path.
/// - Callers outside this file that still open a transcript with Foundation by path are not
///   covered until they call these functions.
///
/// Windows: the same surface exists there, because the shared container mounts the sessions root
/// too (the `shared` branch of `SessionController.containerSpec` has no Windows gate). Every
/// function keeps the Foundation behaviour it replaces, which follows links and does not guard
/// against special files, so none of the guards above applies there.
package typealias TranscriptFileOpen = DescriptorFileOpen
