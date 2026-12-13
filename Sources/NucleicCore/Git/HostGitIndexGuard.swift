import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Why a staging call's index was refused (section 3.14, message M10).
enum HostGitIndexRefusal: String, Error, Sendable, Equatable, CaseIterable {
    case entryName = "entry-name"
    case splitIndex = "split-index"
    case extensionNotAllowed = "extension"
    case format
    case size
    case locked
    case dataRootExposed = "data-root"
    /// Fix round 6d (delta review 7, F3): an earlier call's write-back of this index was interrupted after git had changed
    /// the copy, and could not be finished (the index had changed since the copy was made, or the copy was gone or
    /// damaged), so the index may not match the repository's HEAD. Refused once, after M32's rolled-back notice; the next
    /// call runs.
    case interrupted
}

/// The repository's object format (section 3.14).
enum HostGitObjectFormat: String, Sendable, Equatable, CaseIterable {
    case sha1, sha256

    /// 20 or 32.
    var idLength: Int {
        switch self {
        case .sha1: return 20
        case .sha256: return 32
        }
    }
}

/// Section 3.14. Pure: no file system access, no process.
struct GitIndexFile: Sendable, Equatable {
    static let readLimit = 512 * 1024 * 1024

    let version: Int
    let entryCount: Int
    /// Signatures of the optional extensions the rewrite dropped (`TREE`, `REUC`, `UNTR`, `FSMN`, `EOIE`, `IEOT`, …).
    let droppedExtensions: [String]
    /// The header and the entries exactly as read (every byte checked); then `sdir` when the input had one, always
    /// re-emitted as its 8-byte header with size 0 (an `sdir` with a payload is refused: git writes none); then the app's
    /// own `EOIE` as the last extension, as git's `write_eoie_extension` writes it (the offset of the first extension,
    /// and the hash, in the object format, of each earlier extension's signature and size); then the trailing hash,
    /// recomputed. Every other extension is dropped. git's threaded load looks for an `EOIE` at a fixed distance from
    /// the end of the file and, when it finds a valid one, reads extensions (and, through an `IEOT`, entries) from the
    /// offset it names: with the app's own there, git reads only these bytes, as the app parsed them (finding SF1 of
    /// the fourth H3 review). Under SHA-256 git writes that extension 36 bytes long and its reader expects 24, so it
    /// never finds one and loads sequentially; the spot it looks at still holds the app's bytes.
    let checkedBytes: [UInt8]

    /// The checked index, or why it was refused (section 3.14).
    static func checked(_ bytes: [UInt8], format: HostGitObjectFormat) -> Result<GitIndexFile, HostGitIndexRefusal> {
        // Pass 1: the header, the entries' lengths only, and the extensions (a `link` refuses here, H3-D66).
        let layout: IndexLayout
        switch IndexLayout.read(bytes, idLength: format.idLength) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let read): layout = read
        }
        // Pass 2: every entry's mode, name and order.
        if let refusal = layout.checkEntries(bytes) { return .failure(refusal) }

        // The kept extensions: an empty `sdir` at most (pass 1 refused one with a payload).
        let kept: [UInt8] = layout.hasSparseDirectories ? IndexLayout.emptySparseDirectories : []
        let endOfEntries = IndexLayout.endOfIndexEntries(
            entriesEnd: layout.entriesEnd, keptHeaders: kept, format: format)
        var rewritten: [UInt8] = []
        rewritten.reserveCapacity(layout.entriesEnd + kept.count + endOfEntries.count + format.idLength)
        rewritten.append(contentsOf: bytes[0..<layout.entriesEnd])
        rewritten.append(contentsOf: kept)
        rewritten.append(contentsOf: endOfEntries)
        // An input trailer is never trusted, an all-zero one (`index.skipHash`) included: it is recomputed.
        rewritten.append(contentsOf: IndexLayout.trailer(over: rewritten, format: format))
        return .success(GitIndexFile(
            version: layout.version, entryCount: layout.entries.count,
            droppedExtensions: layout.dropped, checkedBytes: rewritten))
    }

    /// Fix round 6d (delta review 7, F3): whether `bytes` are a whole index as git writes one and as the check accepts it:
    /// the trailing hash matches the content in `format` (or is all zero, git's `index.skipHash`), and pass 1 and pass 2
    /// accept it (no `link`, no unknown required extension, every name, mode and the order as `checked` requires). Launch
    /// recovery writes back only such a copy; the bytes are written as they are (not rewritten), as the call's own
    /// write-back writes git's final copy. Pure.
    static func isIntactCopy(_ bytes: [UInt8], format: HostGitObjectFormat) -> Bool {
        guard bytes.count >= 12 + format.idLength, bytes.count <= readLimit else { return false }
        let contentEnd = bytes.count - format.idLength
        let trailer = bytes[contentEnd...]
        if !trailer.allSatisfy({ $0 == 0 }),
           !trailer.elementsEqual(IndexLayout.trailer(over: Array(bytes[0..<contentEnd]), format: format))
        {
            return false
        }
        guard case .success(let layout) = IndexLayout.read(bytes, idLength: format.idLength) else { return false }
        return layout.checkEntries(bytes) == nil
    }

    /// git's `verify_path` with `core.protectHFS` and `core.protectNTFS` on; `sparseDirectory` allows one trailing "/".
    /// On Windows only, as in git: a name that starts with a drive prefix (`has_dos_drive_prefix`: one character, then
    /// `:`), which is an absolute path there, and git's `is_valid_win32_path` (a component ending in `.` or a space, a
    /// character NTFS forbids, a device name). On macOS and Linux `a:b.txt` or `C:x` is an ordinary relative name, which
    /// git accepts there and which the copy (read only by the app's git on the same host) never shows to a Windows reader
    /// (finding SD of the fourth delta review).
    static func isAllowedName(_ name: [UInt8], sparseDirectory: Bool) -> Bool {
        var path = name[...]
        if sparseDirectory, path.last == IndexName.slash {
            path = path.dropLast()
        }
        // An empty name; a NUL; a backslash anywhere (stricter than git on Linux and macOS, section 3.14).
        guard !path.isEmpty, !path.contains(0), !path.contains(IndexName.backslash) else { return false }
        #if os(Windows)
        guard !IndexName.hasDOSDrivePrefix(path) else { return false }
        guard IndexName.isValidWin32Path(path) else { return false }
        #endif
        var start = path.startIndex
        while true {
            let end = path[start...].firstIndex(of: IndexName.slash) ?? path.endIndex
            // A leading `/`, `//` and a trailing `/` each give an empty component.
            guard IndexName.isAllowedComponent(path[start..<end]) else { return false }
            if end == path.endIndex { return true }
            start = path.index(after: end)
        }
    }
}

/// Staging through a checked copy of the index (section 3.14).
enum HostGitStaging {
    /// Section 3.14: takes `<GIT_DIR>/index.lock`, reads and checks the index, writes the app-owned copy, runs `body` with
    /// the copy's path (the body passes it as `GIT_INDEX_FILE`), then writes the copy back through the held lock. The body
    /// calls `beforeCommit` between its `add` and its `commit`; it throws when the location changed (the work tree's
    /// identity first, then the rest of the location's, then its shape) or the object format of the profile `S` is no
    /// longer the one the index was checked with, after quarantining the repository; it throws without quarantine
    /// (`HostGitIndexRefusal.format`) when `<S>/config` cannot be read as a format at all (git's own write of it, finding
    /// SB), and `HostGitIndexRefusal.entryName` when the copy now holds a submodule entry the checked index did not have
    /// whose `.git` is neither a real directory nor a pointer into the work tree or the common directory (finding N4).
    /// The location resolved for `workTree` must have exactly that work tree, never one above it
    /// (`HostGitRefusal.location(.pointerMismatch)` otherwise). The parser's object format comes from `<S>/config`, the
    /// file git reads for the body's profiled calls; `S` is built or refreshed here as the runner does it for a profiled
    /// call, with `probe` running the builder's git reads. The body may keep a second index at `<copy>.only` (part H's
    /// `land`); every file whose name starts with the copy's name and a `.` (that index, the `.lock`s, git's
    /// `<copy>.stash.<pid>`) is removed with the copy on every path, and files of earlier calls that a crash left behind
    /// are swept at the start. Fix round 6d (delta review 7, F3): every call keeps a write-back record under the data root
    /// from its lock to its end (`IndexWriteBackJournal`); an earlier call's unfinished record for the same index is
    /// settled before the lock is taken (an undone one refuses this call once, `HostGitIndexRefusal.interrupted`); when the
    /// body throws after the repository moved, git's copy is still written back if the index is the one copied. The copy
    /// carries the real index's modification time, and the written-back index the time git left on the copy (item 2).
    /// Throws `HostGitIndexRefusal`, `HostGitRefusal`, or what `body` throws.
    ///
    /// `probe` (the rule, integration round 5a, S-B): it runs the builder's git reads (the pending replay, the listing of
    /// the user's programs and configuration) UNDER the repository's in-process lock (`HostGitRepositoryLock`), so it must
    /// never start a profiled call of the same repository: a `GitRunner` call there (a `config` read with a location is
    /// profiled since round 6e) asks for the same lock and waits for ever (that wait has no bound; DEBUG builds stop at a
    /// `precondition` instead). Production callers pass the runner's `inertProbe(trust:)`; tests pass a probe that runs
    /// plain git (and may change the repository at the builder's first read).
    static func withCheckedIndex<T: Sendable>(
        workTree: String, trust: HostGitTrustSnapshot, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String,
        _ body: @Sendable (_ indexPath: String, _ beforeCommit: @Sendable () throws -> Void) async throws -> T
    ) async throws -> T {
        let started = Date()

        // Step 1: the location as the runner resolves it for a staging call; it must pass.
        let location: HostGitLocation
        switch HostGitLocationResolver.resolve(
            cwd: workTree, args: ["add", "-A"], callerEnvironment: [:], trust: trust)
        {
        case .success(.some(let found)): location = found
        case .success(.none): throw HostGitRefusal.location(.noRepository, repositoryHash: HostGitRefusal.routeKey(forWorkTree: workTree))
        case .failure(let refusal): throw HostGitRefusal.location(refusal, repositoryHash: HostGitRefusal.routeKey(forWorkTree: workTree))
        }
        let commonDirectory = location.commonDirectory
        let hash = HostGitNotices.repositoryHash(commonDirectory: commonDirectory)
        let key = HostGitProfile.repositoryKey(commonDirectory: commonDirectory)
        guard let workTreePath = location.workTree else {
            throw HostGitRefusal.location(.noRepository, repositoryHash: hash)
        }
        // The location must have exactly the work tree the caller named: the same directory after the resolver's own
        // spelling step and link-free walk, with `.git` at it, never a repository found by walking up from it (a worktree
        // whose `.git` is gone inside a checkout above it). A difference is a refusal, never a commit somewhere else.
        guard case .success(let exact) = HostGitLocationResolver.checkWorkTree(workTree, trust: trust),
              exact.workTree == workTreePath, exact.gitDirectory == location.gitDirectory,
              exact.commonDirectory == commonDirectory
        else {
            throw HostGitRefusal.location(.pointerMismatch, repositoryHash: hash)
        }
        // By the path key or by C's device and inode (delta review 2, D7): a new spelling of the same folder is found too.
        if HostGitQuarantine.contains(repositoryHash: key, commonDirectory: commonDirectory) {
            throw HostGitRefusal.quarantined(repositoryHash: hash)
        }
        let report = StagingReport(location: location, workTree: workTreePath, hash: hash)
        let changed = LocationChangeReport(
            key: key, hash: hash, commonDirectory: commonDirectory, workTree: workTreePath)

        // Step 4's copy directory, refused inside an agent-writable root (until H2's mount guard exists).
        guard let copyFolder = try copyDirectory(dataRoot: dataRoot, trust: trust) else {
            throw report.refused(.dataRootExposed)
        }
        // Fix round 6d (delta review 7, F3): the write-back journal beside it, `<dataRoot>/host-git/index-journal`, under
        // the same rule.
        guard let journalFolder = try IndexWriteBackJournal.directory(dataRoot: dataRoot, trust: trust) else {
            throw report.refused(.dataRootExposed)
        }
        // Files an earlier call left when the app or git was killed mid-call (N5): old enough, of no call this process is
        // running, and named by no write-back record (those are settled first, below or at launch).
        sweepOrphans(in: copyFolder, now: Date(), keeping: IndexWriteBackJournal.recordedCopyNames(in: journalFolder))

        // The object format fixes the id length. It comes from the file git reads for the body's calls, `<S>/config`
        // (finding SF2): `S` is built or refreshed here exactly as the runner does it for a profiled call; a builder
        // failure is the refusal the body's first call would get from the runner.
        let profile = try await readProfile(
            location: location, trust: trust, dataRoot: dataRoot, probe: probe, hash: hash, workTree: workTreePath)
        guard let format = HostGitReadRepository.objectFormat(profile: profile) else {
            throw report.refused(.format)
        }

        // The baseline identity, taken after `S`'s build and before anything relies on it. `identity(of:)` re-checks the
        // shape `resolve` accepted, so an entry swapped since step 1 never becomes the baseline: nil is a change, with
        // the same quarantine, lines and notice as a differing identity, never "no baseline, nothing to compare".
        guard let identity = HostGitLocationResolver.identity(of: location) else {
            throw changed.quarantine(what: LocationChangeReport.shape)
        }

        // Step 2: GIT_DIR by descriptor, with the identity just taken (H3-D113), then git's own lock relative to it.
        guard let expected = location.isLinkedWorktree ? identity.admin : identity.common else {
            // `identity(of:)` records the admin directory of every linked worktree; without it nothing is compared.
            throw changed.quarantine(what: LocationChangeReport.shape, commonIdentity: identity.common)
        }
        let gitDirectory: Int32
        do {
            gitDirectory = try HostGitDescriptorFiles.openDirectory(location.gitDirectory, expected: expected)
        } catch {
            // Renamed and replaced (by a link or another folder) since the identity was taken: a change, handled as one.
            // An open that failed with the location unchanged (no descriptor left, say) is refused without quarantine.
            if let what = locationChange(location, since: identity, workTree: workTreePath) {
                throw changed.quarantine(what: what, commonIdentity: identity.common)
            }
            throw HostGitRefusal.location(.pointerMismatch, repositoryHash: hash)
        }
        defer { HostGitDescriptorFiles.close(gitDirectory) }
        // A linked worktree's branch refs live in the common directory: its descriptor, by the identity taken above, for
        // the repository's marks (`RepositoryMarks`, round 6d); nil for a main checkout (the same directory) or when it
        // cannot be opened (the marks then cover the git directory only).
        let commonDescriptor: Int32? = location.isLinkedWorktree
            ? (try? HostGitDescriptorFiles.openDirectory(commonDirectory, expected: identity.common))
            : nil
        defer { if let commonDescriptor { HostGitDescriptorFiles.close(commonDescriptor) } }

        // Fix round 6d (delta review 7, F3): a write-back of this same index that an earlier call left unfinished (the app
        // killed between the lock and the rename, or a write-back not done after a throw) is finished or undone first,
        // before this call takes the lock. Finished: M32's `completed` line, and the call runs. Undone after git had
        // changed the copy and the repository had moved (the index may not match HEAD): M32's `rolled-back` line, and
        // this one call is refused, so that nothing is staged on top before the user has looked. Only the app's own stale
        // lock removed: the `rolled-back` line, and the call runs. A record of a call still running anywhere (its `.live`
        // lock held) is left to that call.
        #if !os(Windows)
        let settled = IndexWriteBackJournal.settle(
            journal: journalFolder, copyFolder: copyFolder, gitDirectory: gitDirectory,
            gitDirectoryPath: Array(location.gitDirectory.utf8), gitDirectoryIdentity: expected,
            commonDirectory: commonDescriptor)
        for outcome in settled { report.recovered(outcome) }
        if settled.contains(.rolledBack) { throw report.refused(.interrupted) }
        #endif

        let lockDescriptor: Int32
        do {
            lockDescriptor = try HostGitDescriptorFiles.lock(named: "index", in: gitDirectory, retryFor: 2)
        } catch {
            throw report.refused(.locked)
        }

        let copyName = UUID().uuidString
        let copyPath = copyFolder + "/" + copyName
        // Registered before any file of this call exists, so that no other call's sweep removes one while it runs.
        StagingCopies.shared.insert(copyName)
        // Contract with R6: when `commitLock` throws, the lock descriptor is still open and `index.lock` may remain, so
        // `abandonLock` runs exactly once; when it returns, it has closed the descriptor and nothing touches it again.
        // `lockDone`: the descriptor is closed and the lock ended (committed, or abandoned before the `defer`).
        var lockDone = false
        // F3: the call's write-back record (nil on Windows, where nothing is journaled), and whether it outlives the call
        // (a write-back that was skipped or failed after git had changed the copy: the next call or launch settles it).
        var journal: IndexWriteBackJournal.Entry?
        var keepRecord = false
        #if DEBUG
        var simulatedKill = false
        #endif
        defer {
            let killed: Bool
            #if DEBUG
            killed = simulatedKill
            #else
            killed = false
            #endif
            if killed {
                // DEBUG only (`testKill`): what a killed app leaves behind. Its descriptors close (the kernel's part, which
                // also drops the record's `.live` lock); `index.lock`, the record and the copy stay.
                if !lockDone { HostGitDescriptorFiles.close(lockDescriptor) }
                journal?.closeLeavingRecord()
            } else {
                if !lockDone {
                    // The record says so before the lock goes: a kill between the two leaves a record that launch
                    // recovery reads as "only the app's own lock to remove", never as a write-back to finish.
                    journal?.markAbandoned()
                    HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: lockDescriptor)
                }
                if keepRecord { journal?.closeLeavingRecord() } else { journal?.closeRemovingRecord() }
                removeCopy(named: copyName, in: copyFolder)
            }
            StagingCopies.shared.remove(copyName)
        }
        // The record exists from here on: the lock's identity, so that launch recovery can tell the lock as the app's own.
        journal = try IndexWriteBackJournal.begin(
            folder: journalFolder, copyName: copyName, repositoryKey: key, commonDirectory: commonDirectory,
            commonDirectoryIdentity: identity.common, workTree: workTreePath, gitDirectory: location.gitDirectory,
            gitDirectoryIdentity: expected, objectFormat: format, lockDescriptor: lockDescriptor)

        // Step 3: read `index` relative to the descriptor. A missing index is an empty one: no copy is written, and git
        // creates the copy itself. Its identity (device, inode, size, both times) is taken before and after the read: the
        // record keeps it as the identity of the bytes copied, so an index written meanwhile (by a process ignoring the
        // held lock) refuses as a held lock does.
        let indexBefore = IndexFiles.state(in: gitDirectory)
        let original: [UInt8]?
        do {
            original = try [UInt8](HostGitDescriptorFiles.readRegularFile(
                named: "index", in: gitDirectory, limit: GitIndexFile.readLimit))
        } catch let failure as SessionFileOpen.Failure {
            if failure.isMissing {
                original = nil
            } else if failure.isTooLarge {
                throw report.refused(.size)
            } else {
                throw report.refused(.format)
            }
        } catch {
            guard isMissingFile(error) else { throw report.refused(.format) }
            original = nil
        }
        let recordedIndex: IndexStamp?
        #if os(Windows)
        // No descriptors, no record (H3-D115): nothing is compared.
        _ = indexBefore
        recordedIndex = nil
        #else
        switch (indexBefore, IndexFiles.state(in: gitDirectory)) {
        case (.absent, .absent) where original == nil:
            recordedIndex = nil
        case (.file(let before), .file(let after)) where before == after && original != nil:
            recordedIndex = before
        default:
            throw report.refused(.locked)
        }
        #endif

        // Step 4: check in memory, then write the checked bytes to the app-owned copy.
        var checked: GitIndexFile?
        if let original {
            switch GitIndexFile.checked(original, format: format) {
            case .failure(let refusal): throw report.refused(refusal)
            case .success(let file): checked = file
            }
            _ = try SessionFileOpen.writeNewFile(copyPath, contents: Data(checked?.checkedBytes ?? []), mode: 0o600)
            // Round 6d, item 2: the copy carries the real index's modification time. git trusts an entry's stat data only
            // when the entry is older than the index FILE it read (`is_racy_timestamp`, `read-cache.c`); a fresh copy made
            // entries git re-checks in the real index look trusted, so git's view differed from plain git's. Best effort:
            // a failure leaves the copy's own time, as before.
            if let recordedIndex { IndexFiles.setModified(path: copyPath, to: recordedIndex) }
        }
        // F3: the repository's marks before git runs (a throw later writes the copy back only when they moved), then the
        // record's `prepared` phase: from here on a kill leaves something to finish or undo.
        let marksBefore = RepositoryMarks.take(gitDirectory: gitDirectory, commonDirectory: commonDescriptor)
        try journal?.prepare(
            index: recordedIndex, marks: marksBefore, checkedSHA256: checked.map { sha256Hex(Data($0.checkedBytes)) })
        let entryCount = checked?.entryCount ?? 0
        let dropped = checked?.droppedExtensions ?? []
        // The submodule entries the checked index already had, by name (finding N4): `beforeCommit` looks only at new ones.
        let originalGitlinks: Set<[UInt8]> = checked.map {
            IndexLayout.gitlinkNames($0.checkedBytes, idLength: format.idLength) ?? []
        } ?? []
        let workTreeBaseline = identity.workTree

        // Step 5: the body stages and commits with `GIT_INDEX_FILE=<copy>`; between its `add` and its `commit` it calls
        // `beforeCommit`, which compares the location with the identity taken above (M3, H3-D34: the work tree first)
        // and the profile's object format with the one the copy was checked with (SF2). The runner refreshes `S` at the
        // start of every profiled call, so a format flipped in the repository's config between the read above and the
        // body's `add` reaches `S` there: that `add` then reads the copy with the other id length, and this check, after
        // the `add` and before the commit, sees `S` changed and refuses the commit. A `<S>/config` that does not parse is
        // not that: only the builder and git write `S`, never the agent, and git's own write of it during the body (any
        // config-writing call in the same `S`) leaves lines the strict parser refuses. It cannot tell the format, so the
        // commit is refused without quarantine (finding SB); the next call's build renders `S` again. Last, the copy is
        // read again for submodule entries the checked index did not have (finding N4, below).
        let beforeCommit: @Sendable () throws -> Void = {
            if let what = HostGitStaging.locationChange(location, since: identity, workTree: workTreePath) {
                throw changed.quarantine(what: what, commonIdentity: identity.common)
            }
            switch HostGitReadRepository.objectFormat(profile: profile) {
            case .some(let now) where now == format:
                break
            case .some:
                throw changed.quarantine(what: LocationChangeReport.objectFormat, commonIdentity: identity.common)
            case .none:
                throw report.refused(.format)
            }
            if let refusal = HostGitStaging.newGitlinkRefusal(
                copyPath: copyPath, format: format, original: originalGitlinks, workTree: workTreePath,
                workTreeIdentity: workTreeBaseline, commonDirectory: commonDirectory)
            {
                throw report.refused(refusal)
            }
        }
        #if DEBUG
        if testKill == .beforeBody {
            simulatedKill = true
            throw SimulatedKill()
        }
        #endif
        let result: T
        do {
            result = try await body(copyPath, beforeCommit)
        } catch {
            // F3 (b): when the body throws, git may already have changed the repository (a commit made and HEAD moved by
            // an earlier step, `MERGE_HEAD` written, a later step refused). The copy is still written back when git changed
            // it and the real index is the file it was copied from (same identity), so the index matches what git left;
            // the body's error is thrown afterwards either way.
            let outcome = writeBackAfterThrow(
                copyPath: copyPath, checkedBytes: checked?.checkedBytes, gitDirectory: gitDirectory,
                commonDirectory: commonDescriptor, marksBefore: marksBefore, lockDescriptor: lockDescriptor,
                journal: &journal,
                quarantined: HostGitQuarantine.contains(repositoryHash: key, commonDirectory: commonDirectory))
            switch outcome {
            case .written:
                lockDone = true
            case .kept:
                lockDone = true
                keepRecord = true
            case .skipped:
                break
            }
            HostGitNotices.log(
                "hostgit.index.writeback repo=\(hash) site=throw outcome=\(outcome.logValue)", dedupeKey: nil)
            throw error
        }
        #if DEBUG
        if testKill == .afterBody {
            simulatedKill = true
            throw SimulatedKill()
        }
        #endif

        // Step 6: the copy's final bytes into the held lock, renamed onto `index` relative to the descriptor.
        let finalBytes: Data
        do {
            finalBytes = try SessionFileOpen.readRegularFile(copyPath, limit: GitIndexFile.readLimit)
        } catch {
            guard (error as? SessionFileOpen.Failure)?.isMissing ?? isMissingFile(error) else { throw error }
            if checked != nil,
               RepositoryMarks.take(gitDirectory: gitDirectory, commonDirectory: commonDescriptor) != marksBefore
            {
                // The copy this call wrote is gone (an older build's sweep, say) and the repository moved: what git did
                // cannot be written back. The record stays, so the next call reports the index as undone and refuses
                // once (F3).
                HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: lockDescriptor)
                journal?.markKept()
                lockDone = true
                keepRecord = true
            }
            // Neither an index nor a copy: nothing to write back; the lock is abandoned and `index` stays absent.
            return result
        }
        // F3: the record names the bytes about to be written, so that a kill after the rename is not mistaken for an
        // index someone else changed. A failure to say so only costs that distinction.
        try? journal?.markWriting(finalSHA256: sha256Hex(finalBytes))
        do {
            // Round 6d, item 2: the new `index` keeps the modification time git left on the copy (its own last write),
            // as plain git's index has its write's time, not the later time of the app's rename.
            try IndexFiles.writeBack(
                finalBytes, modified: IndexFiles.stamp(path: copyPath), gitDirectory: gitDirectory,
                lockDescriptor: lockDescriptor)
        } catch {
            // The write-back failed (as before, the call throws and the lock goes). When the repository moved, the index
            // no longer matches HEAD: the record stays, and the next call (or launch) reports the index as undone and
            // refuses once (F3).
            HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: lockDescriptor)
            lockDone = true
            if RepositoryMarks.take(gitDirectory: gitDirectory, commonDirectory: commonDescriptor) != marksBefore {
                journal?.markKept()
                keepRecord = true
            }
            throw error
        }
        lockDone = true
        #if DEBUG
        if testKill == .afterRename {
            simulatedKill = true
            throw SimulatedKill()
        }
        #endif

        let milliseconds = Int((Date().timeIntervalSince(started) * 1000).rounded())
        let droppedField = dropped.isEmpty ? "-" : dropped.joined(separator: ",")
        HostGitNotices.log(
            "hostgit.index.staged repo=\(hash) entries=\(entryCount) bytes=\(finalBytes.count) "
                + "ms=\(milliseconds) dropped=\(droppedField)",
            dedupeKey: "\(hash)|staged")
        return result
    }

    // MARK: - Private

    /// What `writeBackAfterThrow` did. `written`: the copy is the index now (the lock committed). `kept`: git had changed
    /// the copy but it was not written (the index changed meanwhile, the copy could not be read, or the write failed);
    /// the lock is abandoned and the record outlives the call. `skipped`: nothing to write (no copy, git changed nothing,
    /// the repository is quarantined, no record); the caller's `defer` abandons the lock and removes the record.
    private enum AfterThrow {
        case written
        case kept(reason: String)
        case skipped(reason: String)

        var logValue: String {
            switch self {
            case .written: return "written"
            case .kept(let reason): return "kept reason=\(reason)"
            case .skipped(let reason): return "skipped reason=\(reason)"
            }
        }
    }

    /// F3 (b), the body threw. Nothing is written into a quarantined repository (delta review 7, F3's exception: the
    /// location changed, so nothing more is written there). Nothing is written either when the repository's marks did
    /// not move (`RepositoryMarks`: no commit, merge, reset, stash or checkout happened): the index as it is still matches
    /// HEAD, and a call refused or failed before its commit leaves the index untouched, as it always did (the staging
    /// tests pin that). Otherwise the copy is written back exactly when git changed it and the real index still has the
    /// identity recorded when it was copied; when the index changed meanwhile, the other writer's index stays and the
    /// record stays, so that the next call reports it and refuses once. Never throws.
    private static func writeBackAfterThrow(
        copyPath: String, checkedBytes: [UInt8]?, gitDirectory: Int32, commonDirectory: Int32?,
        marksBefore: RepositoryMarks, lockDescriptor: Int32, journal: inout IndexWriteBackJournal.Entry?,
        quarantined: Bool
    ) -> AfterThrow {
        if quarantined { return .skipped(reason: "quarantined") }
        guard let entry = journal else { return .skipped(reason: "no-record") }
        if RepositoryMarks.take(gitDirectory: gitDirectory, commonDirectory: commonDirectory) == marksBefore {
            return .skipped(reason: "not-moved")
        }
        let final: Data
        do {
            final = try SessionFileOpen.readRegularFile(copyPath, limit: GitIndexFile.readLimit)
        } catch {
            let missing = (error as? SessionFileOpen.Failure)?.isMissing ?? isMissingFile(error)
            // No index before and git wrote none: nothing happened to the index.
            if missing && checkedBytes == nil { return .skipped(reason: "no-copy") }
            HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: lockDescriptor)
            journal?.markKept()
            return .kept(reason: missing ? "copy-missing" : "copy-unreadable")
        }
        // git did not change the copy: the index already holds these entries (bar the extensions the check dropped).
        if let checkedBytes, final.elementsEqual(checkedBytes) { return .skipped(reason: "unchanged") }
        guard IndexFiles.state(in: gitDirectory) == EntryState(entry.record.index) else {
            HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: lockDescriptor)
            journal?.markKept()
            return .kept(reason: "index-changed")
        }
        try? journal?.markWriting(finalSHA256: sha256Hex(final))
        do {
            try IndexFiles.writeBack(
                final, modified: IndexFiles.stamp(path: copyPath), gitDirectory: gitDirectory,
                lockDescriptor: lockDescriptor)
            return .written
        } catch {
            // `commitLock`'s contract: the descriptor is still open and the lock may remain.
            HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: lockDescriptor)
            journal?.markKept()
            return .kept(reason: "write-failed")
        }
    }

    /// `<dataRoot>/host-git/index`, created 0700, canonical; nil when it lies inside an agent-writable root.
    /// Round 6i (SP-S16, H3-D187): "inside" is asked with every spelling (`AgentWritableFolders.contains`: the lexical
    /// one, the link-free walk's, Foundation's, `realpath`'s and the `/private` twins; a spelling it cannot make counts
    /// as inside), not with `realpath`'s alone.
    private static func copyDirectory(dataRoot: URL, trust: HostGitTrustSnapshot) throws -> String? {
        if AgentWritableFolders.contains(dataRoot.path, trust: trust) { return nil }
        let directory = dataRoot
            .appendingPathComponent("host-git", isDirectory: true)
            .appendingPathComponent("index", isDirectory: true)
            .path
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let canonical = canonicalPath(directory)
        if AgentWritableFolders.contains(directory, trust: trust) || AgentWritableFolders.contains(canonical, trust: trust) {
            return nil
        }
        return canonical
    }

    #if DEBUG
    /// Round 6j (review X, X6i-4): the checked index copies' folder (`copyDirectory`) for a test: nil when it lies inside an
    /// agent-writable root of `trust`, else its canonical path. No behaviour change.
    static func testCopyDirectory(dataRoot: URL, trust: HostGitTrustSnapshot) throws -> String? {
        try copyDirectory(dataRoot: dataRoot, trust: trust)
    }

    /// Round 6j (review X, X6i-4): the write-back journal's folder (`IndexWriteBackJournal.directory`) for a test (the
    /// journal enum is private to this file). No behaviour change.
    static func testJournalDirectory(dataRoot: URL, trust: HostGitTrustSnapshot) throws -> String? {
        try IndexWriteBackJournal.directory(dataRoot: dataRoot, trust: trust)
    }
    #endif

    /// `realpath`, or the path as given when it does not resolve.
    fileprivate static func canonicalPath(_ path: String) -> String {
        #if os(Windows)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
        #endif
    }

    /// The copy `<folder>/<name>` and every entry of the app's own folder whose name is `<name>.` and more: the body's
    /// second index `<copy>.only` (part H's `land`, MF1), a `.lock` git left beside either, and `<copy>.stash.<pid>` with
    /// its `.lock`, which a killed `stash push` leaves (N5 of the fourth delta review). A link is removed, never followed.
    /// Names are compared as bytes (round 6d, review 10): `<name>.` then anything, never a `Character` prefix, so a name
    /// whose `.` carries a combining mark is matched as git's names are.
    fileprivate static func removeCopy(named name: String, in folder: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        let dotted = Array((name + ".").utf8)
        for entry in names where HostPathBytes.same(entry, name) || entry.utf8.starts(with: dotted) {
            try? FileManager.default.removeItem(atPath: folder + "/" + entry)
        }
        // A listing that failed still removes the names this file knows.
        for known in [name, name + ".lock", name + ".only", name + ".only.lock"] {
            try? FileManager.default.removeItem(atPath: folder + "/" + known)
        }
    }

    /// How old a leftover of another call must be before the start-of-call sweep removes it: one day. A call's copy and
    /// its companions are rewritten by git at every staging step, each step is bounded by the runner's wall-clock limit
    /// (`GitRunner.defaultTimeout`, ten minutes), and no body runs more than a few dozen steps, so a file of a call that
    /// is still running anywhere (this process, the SDK, a second app instance sharing the data root) is far younger.
    /// Within this process the calls in flight are known exactly (`StagingCopies`) and are never swept, whatever their age.
    private static let orphanAge: TimeInterval = 24 * 60 * 60

    /// N5: removes from the app's copy folder every entry named like a copy (a UUID, alone or followed by `.`) whose call
    /// is not running in this process, whose copy name no write-back record names (`keeping`: round 6d, F3; a running
    /// call of another process or build has one from before its copy exists, and a copy now carries the real index's
    /// modification time, which may be old), and whose modification time is more than `orphanAge` before `now`.
    /// Directories and names of any other shape are left alone; a link is removed, never followed. Best effort: a failure
    /// removes nothing.
    private static func sweepOrphans(in folder: String, now: Date, keeping: Set<String>) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        guard !names.isEmpty else { return }
        let running = StagingCopies.shared.snapshot()
        for name in names {
            guard let owner = copyName(of: name), !running.contains(owner), !keeping.contains(owner) else { continue }
            let path = folder + "/" + name
            // `attributesOfItem` does not follow a link: the entry's own type and time.
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let type = attributes[.type] as? FileAttributeType,
                  type == .typeRegular || type == .typeSymbolicLink,
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > orphanAge
            else { continue }
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    /// The copy name an entry of the copy folder (or of the write-back journal) belongs to: its first 36 BYTES when they
    /// are a UUID as `UUID().uuidString` writes it (ASCII) and the name ends there or goes on with the byte `.`; nil
    /// otherwise. Bytes, not characters (round 6d, review 10): a mark after the 36th byte or after the `.` is never folded
    /// into the UUID or the dot.
    fileprivate static func copyName(of entry: String) -> String? {
        let bytes = Array(entry.utf8)
        guard bytes.count >= 36, bytes[0..<36].allSatisfy({ $0 < 0x80 }) else { return nil }
        let prefix = String(decoding: bytes[0..<36], as: UTF8.self)
        guard UUID(uuidString: prefix)?.uuidString == prefix else { return nil }
        return bytes.count == 36 || bytes[36] == 0x2E ? prefix : nil
    }

    /// Finding N4 of the fourth delta review: a directory whose `.git` file points at a repository elsewhere is recorded
    /// by `add` as a submodule entry carrying that repository's head commit id. Called by `beforeCommit`: the copy as the
    /// body left it is read again, and every submodule entry (mode 160000) whose name the checked index did not have as
    /// one is looked at in the work tree. `.entryName` (M10) when one is refused, `.format` when the copy cannot be read
    /// or parsed (git writes nothing this parser refuses in an honest call), nil when the commit may run. A missing copy
    /// (no index, and the body wrote none) holds no entry.
    private static func newGitlinkRefusal(
        copyPath: String, format: HostGitObjectFormat, original: Set<[UInt8]>, workTree: String,
        workTreeIdentity: SessionFileOpen.Identity?, commonDirectory: String
    ) -> HostGitIndexRefusal? {
        let bytes: [UInt8]
        do {
            bytes = [UInt8](try SessionFileOpen.readRegularFile(copyPath, limit: GitIndexFile.readLimit))
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            return nil
        } catch {
            return isMissingFile(error) ? nil : .format
        }
        guard let names = IndexLayout.gitlinkNames(bytes, idLength: format.idLength) else { return .format }
        let added = names.subtracting(original)
        guard !added.isEmpty else { return nil }
        for name in added.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            guard gitlinkIsInside(
                name, workTree: workTree, workTreeIdentity: workTreeIdentity, commonDirectory: commonDirectory)
            else { return .entryName }
        }
        return nil
    }

    /// Whether the new submodule entry `name` names a repository the work tree itself holds: `<work tree>/<name>/.git`,
    /// reached with every component below the work tree opened without following a link, is a real directory without a
    /// `commondir` entry (an embedded clone, as before), or a regular file `gitdir: <path>` (read bounded, without
    /// following a link) whose target, resolved against the entry's directory and then by `realpath`, lies inside the
    /// common directory (where `git submodule add` puts a submodule's git directory; a linked worktree's admin directory
    /// lies there too) or inside the work tree without a `commondir` entry. A link, anything else, nothing, or a pointer
    /// anywhere else: false. (`commondir` would make git resolve the ref `HEAD` names in the directory it points at.) What
    /// stays open: an entry swapped between git's `add` and this look; what git then recorded is a commit id, not file
    /// content.
    private static func gitlinkIsInside(
        _ name: [UInt8], workTree: String, workTreeIdentity: SessionFileOpen.Identity?, commonDirectory: String
    ) -> Bool {
        let components = name.split(separator: IndexName.slash, omittingEmptySubsequences: false)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && !$0.elementsEqual([0x2E]) && !$0.elementsEqual([0x2E, 0x2E]) }),
              let relative = HostPathBytes.validUTF8(name)
        else { return false }
        let pointer: Data
        #if os(Windows)
        var directory = workTree
        for component in components {
            directory += "/" + String(decoding: component, as: UTF8.self)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: directory),
                  (attributes[.type] as? FileAttributeType) == .typeDirectory
            else { return false }
        }
        let dotGit = directory + "/.git"
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: dotGit),
              let type = attributes[.type] as? FileAttributeType
        else { return false }
        if type == .typeDirectory { return !entryExists(dotGit + "/commondir") }
        guard type == .typeRegular,
              let content = try? SessionFileOpen.readRegularFile(dotGit, limit: HostGitLocationResolver.pointerReadLimit)
        else { return false }
        pointer = content
        #else
        guard let root = try? HostGitDescriptorFiles.openDirectory(workTree, expected: workTreeIdentity) else {
            return false
        }
        var directory = root
        defer { HostGitDescriptorFiles.close(directory) }
        for component in components {
            var path = component.map { CChar(bitPattern: $0) }
            path.append(0)
            let next = path.withUnsafeBufferPointer { buffer -> Int32 in
                openat(directory, buffer.baseAddress!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else { return false }
            HostGitDescriptorFiles.close(directory)
            directory = next
        }
        var info = stat()
        guard fstatat(directory, ".git", &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            // A `commondir` there makes git read the refs `HEAD` names from the directory it points at.
            guard let dotGit = try? HostGitDescriptorFiles.openDirectory(named: ".git", in: directory) else {
                return false
            }
            defer { HostGitDescriptorFiles.close(dotGit) }
            var common = stat()
            return fstatat(dotGit, "commondir", &common, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
        case S_IFREG:
            guard let content = try? HostGitDescriptorFiles.readRegularFile(
                named: ".git", in: directory, limit: HostGitLocationResolver.pointerReadLimit)
            else { return false }
            pointer = content
        default:
            return false
        }
        #endif
        // Bytes, as git reads the file (round 6d, review 10): one trailing LF, then one CR, removed (a `Character` view
        // would see CR LF as one character and keep both, refusing an honest CRLF pointer); then `gitdir: ` and a target
        // without LF or NUL that is valid UTF-8 (the path is handed to `realpath` as its own bytes).
        var bytes = [UInt8](pointer)
        if bytes.last == 0x0A { bytes.removeLast() }
        if bytes.last == 0x0D { bytes.removeLast() }
        let prefix = Array("gitdir: ".utf8)
        guard bytes.starts(with: prefix) else { return false }
        let targetBytes = Array(bytes.dropFirst(prefix.count))
        guard !targetBytes.isEmpty, !targetBytes.contains(0x0A), !targetBytes.contains(0),
              let target = HostPathBytes.validUTF8(targetBytes)
        else { return false }
        // git resolves a relative pointer against the directory that holds the `.git` file, then by the real path (a
        // `..` after a link goes where the kernel goes, so no lexical step comes first). A target that does not resolve
        // is no repository git could have read.
        let joined = targetBytes.first == HostPathBytes.slash ? target : workTree + "/" + relative + "/" + target
        #if os(Windows)
        let resolved = URL(fileURLWithPath: joined).standardizedFileURL.resolvingSymlinksInPath().path
        #else
        guard let real = realpath(joined, nil) else { return false }
        let resolved = String(cString: real)
        free(real)
        #endif
        // Containment by bytes (`HostPathBytes.isInside`): the root itself, or the root's bytes then `/`. Both sides are
        // `realpath` results.
        if HostPathBytes.isInside(resolved, root: canonicalPath(commonDirectory)) { return true }
        // Inside the work tree, as for a `.git` directory: no `commondir` sending git's ref reads elsewhere.
        return HostPathBytes.isInside(resolved, root: canonicalPath(workTree)) && !entryExists(resolved + "/commondir")
    }

    /// `lstat` of `path` succeeds (any entry, a dangling link included); on Windows, Foundation's attributes, which do not
    /// follow a link either.
    private static func entryExists(_ path: String) -> Bool {
        #if os(Windows)
        return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
        #else
        var info = stat()
        return lstat(path, &info) == 0
        #endif
    }

    /// `S` for `location`, built or refreshed as the runner builds it before a profiled call: the user's programs
    /// (3.6.5) and `HostGitReadRepository.readLocation`, with `probe` for the builder's git reads. A failure is what the
    /// runner turns it into for a profiled call: M11's notice and `HostGitRefusal.profileUnavailable` (R1 logs LOG13).
    /// `probe`: see `withCheckedIndex` (it runs under the repository's in-process lock and must not start a profiled call
    /// of the same repository; production callers pass the runner's `inertProbe(trust:)`).
    private static func readProfile(
        location: HostGitLocation, trust: HostGitTrustSnapshot, dataRoot: URL,
        probe: @escaping @Sendable ([String], String) async throws -> String, hash: String, workTree: String
    ) async throws -> HostGitReadLocation {
        // A replay a crashed config-writing call left pending is completed first (delta review 5, section 5; the
        // builder's fix note, item 5), through the runner's own step and under the same two locks (the repository's
        // in-process lock, then `P/.lock`): a build or refresh here would otherwise render `S/config` again from
        // `<C>/config` and wipe what git wrote there before the replay lists it, and the format would be read from a file
        // the replay is about to change. Without an identity the builder refuses below anyway, so nothing is rendered.
        if HostGitReplayJournal.pending(commonDirectory: location.commonDirectory, dataRoot: dataRoot) != nil,
           let identity = HostGitLocationResolver.identity(of: location)
        {
            let replay: String?
            do {
                replay = try await HostGitRepositoryLock.completePendingReplay(
                    location: location, identity: identity, dataRoot: dataRoot, probe: probe)
            } catch {
                // The lock's own failure, as it is (round 6e, review A1 S3-6, the runner's `lockFailure`):
                // `repositoryBusy` (M26) when `P/.lock` was not taken by its deadline (another app process holds it),
                // `buildFailed` when it cannot be used (a link, not a regular file); any other error `buildFailed`.
                // Round 6d reported every failure as M26, "another copy of Nucleic is working in this repository".
                let failure = (error as? HostGitProfileFailure) ?? .buildFailed
                HostGitNotices.post(HostGitNotice(
                    kind: .profileUnavailable, commonDirectory: location.commonDirectory, workTree: workTree,
                    redactedKeys: [], verb: "commit", detail: failure.detailCode))
                throw HostGitRefusal.profileUnavailable(failure, repositoryHash: hash)
            }
            if let replay {
                // LOG18, as the runner writes it for its own pending step.
                HostGitNotices.log(
                    "hostgit.profile.after repo=\(hash) verb=commit replayed=0 replay=\(replay) "
                        + "fixedPointers=0 links=ok head=ok pruned=0",
                    dedupeKey: nil)
            }
        }
        let userPrograms = await HostGitUserProgramCache.shared.programs(location: location, trust: trust, probe: probe)
        switch await HostGitReadRepository.readLocation(
            for: location, userPrograms: userPrograms, trust: trust,
            keepsRepositoryPrograms: trust.keepsRepositoryPrograms(commonDirectory: location.commonDirectory),
            dataRoot: dataRoot, probe: probe)
        {
        case .success(let profile):
            return profile
        case .failure(let failure):
            // Round 6e (review A2, the open site of the wiring step): an unknown extension is told by name, as the
            // runner's `profileFailureRefusal` (private there) does: the name only in the banner's checked form, in the
            // notice's keys and the refusal; any other name, or none recorded, gives the unnamed text.
            if failure == .unknownExtension,
               let key = await HostGitReadRepository.unknownExtensionKey(commonDirectory: location.commonDirectory)
            {
                let name = HostGitNoticeTexts.extensionName(in: [key])
                HostGitNotices.post(HostGitNotice(
                    kind: .profileUnavailable, commonDirectory: location.commonDirectory, workTree: workTree,
                    redactedKeys: name.map { ["extensions." + $0] } ?? [], verb: "commit", detail: failure.detailCode))
                throw HostGitRefusal.unknownExtension(name: name ?? "", repositoryHash: hash)
            }
            HostGitNotices.post(HostGitNotice(
                kind: .profileUnavailable, commonDirectory: location.commonDirectory, workTree: workTree,
                redactedKeys: [], verb: "commit", detail: failure.detailCode))
            throw HostGitRefusal.profileUnavailable(failure, repositoryHash: hash)
        }
    }

    /// What changed since `identity` was taken, as `beforeCommit` and the open of GIT_DIR report it: the work tree's own
    /// entry first (M3); then the rest of the location (`HostGitLocationResolver.change`); then the shape `resolve`
    /// accepted (`identity(of:)` nil, a change by the identity contract). Nil when nothing changed.
    private static func locationChange(
        _ location: HostGitLocation, since identity: HostGitLocationIdentity, workTree: String
    ) -> String? {
        // A baseline without the work tree's identity compares as changed, never as "nothing to compare".
        guard let before = identity.workTree,
              HostGitLocationIdentity.workTreeIdentity(workTree) == before
        else { return HostGitLocationChange.workTreeIdentity.rawValue }
        if let change = HostGitLocationResolver.change(after: location, since: identity) { return change.rawValue }
        if HostGitLocationResolver.identity(of: location) == nil { return LocationChangeReport.shape }
        return nil
    }

    /// A Foundation "no such file" (the Windows fallbacks read by path).
    private static func isMissingFile(_ error: Error) -> Bool {
        guard let cocoa = error as? CocoaError else { return false }
        return cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile
    }
}

/// The copy names of the `withCheckedIndex` calls running in this process (N5): the start-of-call sweep never removes a
/// file of one of them, whatever its age.
private final class StagingCopies: @unchecked Sendable {
    static let shared = StagingCopies()
    private let lock = NSLock()
    private var names: Set<String> = []

    func insert(_ name: String) { lock.withLock { _ = names.insert(name) } }
    func remove(_ name: String) { lock.withLock { _ = names.remove(name) } }
    func snapshot() -> Set<String> { lock.withLock { names } }
}

// MARK: - Fix round 6d: interrupted write-backs (delta review 7, F3)

#if DEBUG
extension HostGitStaging {
    /// Tests only: where `withCheckedIndex` stops as if the app had been killed there. It throws `SimulatedKill` and leaves
    /// what a killed process leaves: `index.lock` (unless already renamed), the write-back record and the copy stay; its
    /// descriptors close (which drops the record's `.live` lock, as the kernel does at a process's death). Release builds
    /// have neither the point nor the flag.
    enum TestKillPoint: Sendable, Equatable {
        /// The copy and the record are written, the lock is held; the body has not run.
        case beforeBody
        /// The body returned (git changed the copy, HEAD may have moved); nothing written back.
        case afterBody
        /// The copy was renamed onto `index`; the record is not yet removed.
        case afterRename
    }

    @TaskLocal static var testKill: TestKillPoint?

    struct SimulatedKill: Error, Equatable {}
}
#endif

/// Launch recovery of index write-backs a killed app left unfinished (delta review 7, F3), and the outcomes the wrapper
/// reports when it settles them itself. The records live under `<dataRoot>/host-git/index-journal` (never in the
/// repository); see `IndexWriteBackJournal`.
enum HostGitIndexWriteBack {
    /// What settling one record did.
    enum Outcome: String, Sendable, Equatable {
        /// git's copy was written over the index, through the app's own lock or a new one (M32 `completed`).
        case completed
        /// The rename had happened before the app died; only the record was left (log line only).
        case alreadyDone = "already-done"
        /// git had changed the copy and the repository had moved, but the copy could not be written (the index changed
        /// since the copy was made, the copy is gone or damaged, or the write failed): the index is kept as it is and the
        /// app's own lock, if still there, removed (M32 `rolled-back`; the wrapper refuses its call once).
        case rolledBack = "rolled-back"
        /// Only the app's own stale `index.lock` was removed: git had changed nothing that needs the index to follow (M32
        /// `rolled-back`, which is true: the index is as it was).
        case released
        /// Nothing left to do (log line only).
        case cleared
        /// Left for later: a call still running anywhere holds the record, a foreign `index.lock` stands where the
        /// write-back must go, or the repository's folder is missing (kept up to 30 days).
        case deferred
        /// The record named a repository that is gone (its folder now has another identity, or has been missing more
        /// than 30 days), or could not be read as a record: removed, nothing done in any repository.
        case dropped

        /// M32's detail code for the notice, or nil for a log line only.
        var noticeDetail: String? {
            switch self {
            case .completed: return "completed"
            case .rolledBack, .released: return "rolled-back"
            case .alreadyDone, .cleared, .deferred, .dropped: return nil
            }
        }
    }

    /// The launch step (`AppStore.recoverInterruptedGitOperations`, first): every record of a call that no longer runs
    /// is settled, off the caller's actor. Never throws.
    static func recoverAtLaunch(dataRoot: URL) async {
        let trust = HostGitTrust.current
        #if DEBUG
        // A detached task inherits no task-local value: a test's log capture is handed over explicitly.
        let capture = HostGitNotices.testCapture
        await Task.detached(priority: .utility) {
            HostGitIndexWriteBack.recover(dataRoot: dataRoot, trust: trust, capture: capture)
        }.value
        #else
        await Task.detached(priority: .utility) {
            _ = HostGitIndexWriteBack.recover(dataRoot: dataRoot, trust: trust, now: Date())
        }.value
        #endif
    }

    #if DEBUG
    /// `recover` with a test's log capture bound (synchronous, so the synchronous `withValue` is the one called).
    private static func recover(dataRoot: URL, trust: HostGitTrustSnapshot, capture: HostGitLogCapture?) {
        HostGitNotices.$testCapture.withValue(capture) {
            _ = HostGitIndexWriteBack.recover(dataRoot: dataRoot, trust: trust, now: Date())
        }
    }
    #endif

    /// Settles every record under `dataRoot` that no running call holds, logs one line per record and posts M32 where
    /// something was done. Nothing is read or written when the data root, the journal or the copy folder lies inside an
    /// agent-writable root of `trust` (the records would not be the app's own).
    static func recover(dataRoot: URL, trust: HostGitTrustSnapshot, now: Date) -> [Outcome] {
        #if os(Windows)
        return []
        #else
        let hostGit = dataRoot.appendingPathComponent("host-git", isDirectory: true)
        let journalPath = hostGit.appendingPathComponent(IndexWriteBackJournal.folderName, isDirectory: true).path
        guard IndexFiles.pathExists(journalPath) else { return [] }
        let journal = HostGitStaging.canonicalPath(journalPath)
        let copyFolderPath = hostGit.appendingPathComponent("index", isDirectory: true).path
        let copyFolder = HostGitStaging.canonicalPath(copyFolderPath)
        // Round 6i (SP-S16, H3-D187): every spelling of each folder (lexical and `realpath` among them), not `realpath`'s
        // alone.
        guard !AgentWritableFolders.contains(dataRoot.path, trust: trust),
              !AgentWritableFolders.contains(journalPath, trust: trust),
              !AgentWritableFolders.contains(journal, trust: trust),
              !AgentWritableFolders.contains(copyFolderPath, trust: trust),
              !AgentWritableFolders.contains(copyFolder, trust: trust)
        else {
            HostGitNotices.log("hostgit.index.recovered repo=- site=launch outcome=skipped reason=data-root", dedupeKey: nil)
            return []
        }
        guard let folder = try? IndexWriteBackJournal.openFolder(journal) else { return [] }
        defer { HostGitDescriptorFiles.close(folder) }
        var outcomes: [Outcome] = []
        for name in IndexWriteBackJournal.recordNames(journal) {
            guard case .held(let live) = IndexWriteBackJournal.hold(name, in: folder) else {
                outcomes.append(.deferred)
                continue
            }
            let outcome: Outcome
            var settledRecord: IndexWriteBackJournal.Record?
            switch IndexWriteBackJournal.readRecord(name, in: folder) {
            case .missing:
                IndexWriteBackJournal.release(live)
                continue
            case .otherVersion:
                IndexWriteBackJournal.release(live)
                outcomes.append(.deferred)
                continue
            case .damaged:
                // Not acted on: no lock can be proved the app's own from it. The record and its copy go.
                outcome = .dropped
            case .record(let record):
                settledRecord = record
                outcome = recoverOne(record, copyFolder: copyFolder, now: now)
            }
            IndexWriteBackJournal.finish(name, outcome: outcome, folder: folder, live: live, copyFolder: copyFolder)
            report(outcome, record: settledRecord)
            outcomes.append(outcome)
        }
        IndexWriteBackJournal.sweepLoneLiveFiles(journal, folder: folder)
        return outcomes
        #endif
    }

    #if !os(Windows)
    /// One record at launch: its git directory opened by the recorded path and identity (a link at its last component,
    /// or another directory there, is not it), its common directory likewise for a linked worktree, then `resolve`.
    private static func recoverOne(
        _ record: IndexWriteBackJournal.Record, copyFolder: String, now: Date
    ) -> Outcome {
        guard let path = HostPathBytes.validUTF8(record.gitDirectory) else { return .dropped }
        let gitDirectory: Int32
        do {
            gitDirectory = try HostGitDescriptorFiles.openDirectory(
                path, expected: SessionFileOpen.Identity(
                    device: record.gitDirectoryDevice, inode: record.gitDirectoryInode))
        } catch let failure as SessionFileOpen.Failure where failure.code == ESTALE {
            // Another directory at that path: the repository the record names is gone, and so is its lock.
            return .dropped
        } catch {
            // Missing, or not openable now (an unmounted volume, a link at the path): kept a while, then given up.
            return now.timeIntervalSince1970 - record.createdAt > IndexWriteBackJournal.missingRepositoryAge
                ? .dropped : .deferred
        }
        defer { HostGitDescriptorFiles.close(gitDirectory) }
        var common: Int32?
        if record.commonDirectory != record.gitDirectory,
           let commonPath = HostPathBytes.validUTF8(record.commonDirectory),
           let device = record.commonDirectoryDevice, let inode = record.commonDirectoryInode
        {
            common = try? HostGitDescriptorFiles.openDirectory(
                commonPath, expected: SessionFileOpen.Identity(device: device, inode: inode))
        }
        defer { if let common { HostGitDescriptorFiles.close(common) } }
        return IndexWriteBackJournal.resolve(
            record, gitDirectory: gitDirectory, commonDirectory: common, copyFolder: copyFolder)
    }
    #endif

    /// LOG line `hostgit.index.recovered`, and M32 where something was done (never a path: the repository's hash).
    private static func report(_ outcome: Outcome, record: IndexWriteBackJournal.Record?) {
        let common = record.flatMap { HostPathBytes.validUTF8($0.commonDirectory) }
        let hash = common.map { HostGitNotices.repositoryHash(commonDirectory: $0) } ?? "-"
        HostGitNotices.log(
            "hostgit.index.recovered repo=\(hash) site=launch outcome=\(outcome.rawValue)", dedupeKey: nil)
        guard let detail = outcome.noticeDetail, let common else { return }
        HostGitNotices.post(HostGitNotice(
            kind: .indexRecovered, commonDirectory: common,
            workTree: record.flatMap { HostPathBytes.validUTF8($0.workTree) }, redactedKeys: [], verb: "commit",
            detail: detail))
    }
}

/// One entry of a git directory, by `fstatat` without following a link: absent, a regular file with its stamp, or
/// anything else (a link, a directory, a FIFO, an error).
private enum EntryState: Codable, Equatable, Sendable {
    case absent
    case file(IndexStamp)
    case other

    init(_ stamp: IndexStamp?) {
        self = stamp.map { .file($0) } ?? .absent
    }
}

/// A regular file's identity as the write-back record keeps it: device, inode, size, and the modification and status
/// change times to the nanosecond. A write in place changes the status change time, which no process can set back; a
/// replacement changes the inode (while the old file is still linked).
private struct IndexStamp: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
}

#if !os(Windows)
extension IndexStamp {
    init(_ info: stat) {
        #if canImport(Darwin)
        let modified = info.st_mtimespec
        let changed = info.st_ctimespec
        #else
        let modified = info.st_mtim
        let changed = info.st_ctim
        #endif
        self.init(
            device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino),
            size: Int64(info.st_size), modifiedSeconds: Int64(modified.tv_sec),
            modifiedNanoseconds: Int64(modified.tv_nsec), changedSeconds: Int64(changed.tv_sec),
            changedNanoseconds: Int64(changed.tv_nsec))
    }

    /// The modification time, for `futimens`.
    var modified: timespec {
        timespec(tv_sec: time_t(modifiedSeconds), tv_nsec: Int(modifiedNanoseconds))
    }
}
#endif

/// The SHA-256 of `data` in lowercase hex.
private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { byte in
        let hex = String(byte, radix: 16)
        return byte < 0x10 ? "0" + hex : hex
    }.joined()
}

/// The index file of a git directory, by descriptor.
private enum IndexFiles {
    /// `index` in `directory`.
    static func state(in directory: Int32) -> EntryState {
        entryState(named: "index", in: directory)
    }

    static func entryState(named name: String, in directory: Int32) -> EntryState {
        #if os(Windows)
        return .absent
        #else
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT || errno == ENOTDIR ? .absent : .other
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .other }
        return .file(IndexStamp(info))
        #endif
    }

    /// `lstat` of `path` succeeds.
    static func pathExists(_ path: String) -> Bool {
        #if os(Windows)
        return FileManager.default.fileExists(atPath: path)
        #else
        var info = stat()
        return lstat(path, &info) == 0
        #endif
    }

    /// The stamp of the regular file at `path` (the app's own copy folder), not following a link; nil otherwise.
    static func stamp(path: String) -> IndexStamp? {
        #if os(Windows)
        return nil
        #else
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return IndexStamp(info)
        #endif
    }

    /// Round 6d, item 2: gives the app's copy at `path` (opened without following a link) `stamp`'s modification time,
    /// through its descriptor. Best effort.
    static func setModified(path: String, to stamp: IndexStamp) {
        #if !os(Windows)
        guard let descriptor = try? SessionFileOpen.openExisting(path, .write) else { return }
        defer { HostGitDescriptorFiles.close(descriptor) }
        var times = [stamp.modified, stamp.modified]
        _ = futimens(descriptor, &times)
        #endif
    }

    /// The SHA-256 of `index` in `directory` (bounded as the wrapper reads it), or nil.
    static func contentSHA256(in directory: Int32) -> String? {
        guard let data = try? HostGitDescriptorFiles.readRegularFile(
            named: "index", in: directory, limit: GitIndexFile.readLimit)
        else { return nil }
        return sha256Hex(data)
    }

    /// Step 6 of the wrapper, and launch recovery's: `contents` into the held lock and renamed onto `index`
    /// (`commitLock`, which also gives the lock the replaced index's permission bits); then the new `index` gets
    /// `modified`'s modification time through a close-on-exec duplicate of the lock's descriptor, so the very file
    /// renamed is the one changed (round 6d, item 2: git's own time on the copy, not the time of the rename); then the git
    /// directory is synced, so the rename is durable before a record is removed. Throws what `commitLock` throws, with its
    /// contract: on a throw the lock's descriptor is still open and the caller abandons it.
    static func writeBack(_ contents: Data, modified: IndexStamp?, gitDirectory: Int32, lockDescriptor: Int32) throws {
        #if os(Windows)
        try HostGitDescriptorFiles.commitLock(
            named: "index", in: gitDirectory, lockDescriptor: lockDescriptor, contents: contents)
        #else
        let kept: Int32 = modified == nil ? -1 : fcntl(lockDescriptor, F_DUPFD_CLOEXEC, 0)
        defer { if kept >= 0 { HostGitDescriptorFiles.close(kept) } }
        try HostGitDescriptorFiles.commitLock(
            named: "index", in: gitDirectory, lockDescriptor: lockDescriptor, contents: contents)
        if kept >= 0, let modified {
            var times = [modified.modified, modified.modified]
            _ = futimens(kept, &times)
        }
        _ = fsync(gitDirectory)
        #endif
    }
}

/// F3: what moves when the repository's HEAD or its operation state moves, by `fstatat` relative to descriptors and
/// without following a link: `HEAD`, `ORIG_HEAD`, `MERGE_HEAD`, `CHERRY_PICK_HEAD`, `REVERT_HEAD` and `logs/HEAD` in the
/// git directory; `packed-refs`, `refs/stash` and `logs/refs/stash` in the common directory; and the branch ref `HEAD`
/// names (`ref: refs/…`) with its reflog. A commit, a merge, a reset, a stash and a checkout each change one of them. The
/// wrapper writes a copy back after a throw (and launch recovery after a kill) only when they changed: otherwise the
/// index as it is still matches HEAD, and a refused or failed call leaves it untouched, as it always did.
private struct RepositoryMarks: Codable, Equatable, Sendable {
    var headReference: [UInt8]?
    var entries: [EntryState]

    static func take(gitDirectory: Int32, commonDirectory: Int32?) -> RepositoryMarks {
        #if os(Windows)
        return RepositoryMarks(headReference: nil, entries: [])
        #else
        var entries = ["HEAD", "ORIG_HEAD", "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"].map {
            IndexFiles.entryState(named: $0, in: gitDirectory)
        }
        entries.append(state(of: [Array("logs".utf8), Array("HEAD".utf8)], in: gitDirectory))
        let common = commonDirectory ?? gitDirectory
        entries.append(IndexFiles.entryState(named: "packed-refs", in: common))
        entries.append(state(of: [Array("refs".utf8), Array("stash".utf8)], in: common))
        entries.append(state(of: [Array("logs".utf8), Array("refs".utf8), Array("stash".utf8)], in: common))
        let reference = headReference(in: gitDirectory)
        if let reference {
            let parts = reference.split(separator: HostPathBytes.slash, omittingEmptySubsequences: false)
                .map { Array($0) }
            entries.append(state(of: parts, in: common))
            entries.append(state(of: [Array("logs".utf8)] + parts, in: common))
        }
        return RepositoryMarks(headReference: reference, entries: entries)
        #endif
    }

    #if !os(Windows)
    /// The ref `HEAD` names, as bytes (`refs/…`), when `HEAD` is a regular file `ref: refs/<components>` whose components
    /// are plain (no empty, `.` or `..` component, no NUL), at most 64 of them; nil otherwise (a detached HEAD is marked
    /// by `HEAD` itself).
    private static func headReference(in gitDirectory: Int32) -> [UInt8]? {
        guard let data = try? HostGitDescriptorFiles.readRegularFile(named: "HEAD", in: gitDirectory, limit: 4096)
        else { return nil }
        var bytes = [UInt8](data)
        if bytes.last == 0x0A { bytes.removeLast() }
        let prefix = Array("ref: ".utf8)
        guard bytes.starts(with: prefix) else { return nil }
        let reference = Array(bytes.dropFirst(prefix.count))
        let parts = reference.split(separator: HostPathBytes.slash, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.count <= 64, parts.first.map({ Array($0) }) == Array("refs".utf8),
              parts.allSatisfy({ HostPathBytes.isComponent(bytes: Array($0)) && !$0.contains(0x0D) })
        else { return nil }
        return reference
    }

    /// The entry at `path` below `directory`: each directory component opened `O_NOFOLLOW`, the last one `fstatat`.
    private static func state(of path: [[UInt8]], in directory: Int32) -> EntryState {
        guard let last = path.last else { return .other }
        var current = directory
        var opened: [Int32] = []
        defer { for descriptor in opened { HostGitDescriptorFiles.close(descriptor) } }
        for component in path.dropLast() {
            let name = component.map { CChar(bitPattern: $0) } + [0]
            let next = name.withUnsafeBufferPointer { buffer -> Int32 in
                guard let base = buffer.baseAddress else { return -1 }
                return openat(current, base, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard next >= 0 else { return errno == ENOENT || errno == ENOTDIR ? .absent : .other }
            opened.append(next)
            current = next
        }
        var info = stat()
        let name = last.map { CChar(bitPattern: $0) } + [0]
        let found = name.withUnsafeBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return fstatat(current, base, &info, AT_SYMLINK_NOFOLLOW)
        }
        guard found == 0 else { return errno == ENOENT || errno == ENOTDIR ? .absent : .other }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .other }
        return .file(IndexStamp(info))
    }
    #endif
}

/// `<GIT_DIR>/index.lock` against the identity the record keeps for the app's own.
private enum LockFiles {
    enum State: Equatable {
        /// A regular file with the recorded device and inode: provably the lock the app created.
        case own
        case absent
        /// Anything else: another process's lock, a link, a lock the record no longer claims. Never touched.
        case foreign
    }

    static func state(in directory: Int32, recorded: IndexWriteBackJournal.LockStamp?) -> State {
        #if os(Windows)
        return .foreign
        #else
        var info = stat()
        guard fstatat(directory, "index.lock", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .absent : .foreign
        }
        guard let recorded, (info.st_mode & S_IFMT) == S_IFREG,
              IndexWriteBackJournal.LockStamp(info) == recorded
        else { return .foreign }
        return .own
        #endif
    }

    /// Removes `index.lock` only while it is the app's own (checked just before the `unlinkat`). True when removed.
    static func removeOwn(in directory: Int32, recorded: IndexWriteBackJournal.LockStamp?) -> Bool {
        #if os(Windows)
        return false
        #else
        guard state(in: directory, recorded: recorded) == .own else { return false }
        return unlinkat(directory, "index.lock", 0) == 0
        #endif
    }

    /// The app's own `index.lock` opened for writing (no link followed; the descriptor's identity is the recorded one),
    /// emptied, blocking: a lock `commitLock` can finish. Nil otherwise.
    static func reopenOwn(in directory: Int32, recorded: IndexWriteBackJournal.LockStamp?) -> Int32? {
        #if os(Windows)
        return nil
        #else
        guard let recorded else { return nil }
        let descriptor = openat(directory, "index.lock", O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              IndexWriteBackJournal.LockStamp(info) == recorded, ftruncate(descriptor, 0) == 0
        else {
            HostGitDescriptorFiles.close(descriptor)
            return nil
        }
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) }
        return descriptor
        #endif
    }
}

/// F3: one record per `withCheckedIndex` call, `<dataRoot>/host-git/index-journal/<copy name>.json` (0600, written by
/// `replaceFile`: a temporary file, `fsync`, rename), and beside it `<copy name>.live`, which the call holds under an
/// exclusive `flock` from before the record exists until after it is removed. The kernel drops that lock when the
/// process dies, so a record whose `.live` lock can be taken belongs to a call that is no longer running, in this process
/// or any other (another build sharing the data root included); one that cannot is left alone. The record keeps what
/// finishing or undoing needs: the repository (its key, its common and git directory as bytes with their identities, the
/// index's path as bytes, the object format), the copy's name (the copy is `<dataRoot>/host-git/index/<name>`: a name,
/// never a path, so a record cannot point elsewhere), the identity of `index.lock` once taken, the identity of `index` as
/// read and copied, the repository's marks before the body ran, the SHA-256 of the checked copy and, once known, of the
/// bytes being written back. Phases: `locked` (the lock taken, nothing read), `prepared` (the copy written: the body may
/// run), `writing` (the final bytes about to be renamed onto `index`), `abandoned` (the call decided to write nothing: only
/// its lock to remove). `kept`: the call ended without writing back although git had changed the copy and the
/// repository had moved.
private enum IndexWriteBackJournal {
    static let folderName = "index-journal"
    static let recordLimit = 64 * 1024
    /// A record whose repository folder is missing is kept this long (an unmounted volume comes back), then dropped.
    static let missingRepositoryAge: TimeInterval = 30 * 24 * 60 * 60
    static let currentVersion = 1

    enum Phase: String, Codable, Sendable {
        case locked, prepared, writing, abandoned
    }

    struct LockStamp: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
    }

    struct Record: Codable, Equatable, Sendable {
        var version: Int
        var repositoryKey: String
        var commonDirectory: [UInt8]
        var commonDirectoryDevice: UInt64?
        var commonDirectoryInode: UInt64?
        var workTree: [UInt8]
        var gitDirectory: [UInt8]
        var gitDirectoryDevice: UInt64
        var gitDirectoryInode: UInt64
        var indexPath: [UInt8]
        var objectFormat: String
        var copyName: String
        var createdAt: Double
        var phase: Phase
        var lock: LockStamp?
        var index: IndexStamp?
        var marks: RepositoryMarks?
        var checkedSHA256: String?
        var finalSHA256: String?
        var kept: Bool
    }

    /// The running call's record and its two descriptors (the journal folder, the held `.live` file).
    struct Entry: Sendable {
        let folder: Int32
        let live: Int32
        var record: Record

        func save() throws {
            try IndexWriteBackJournal.save(record, in: folder)
        }

        mutating func prepare(index: IndexStamp?, marks: RepositoryMarks, checkedSHA256: String?) throws {
            record.phase = .prepared
            record.index = index
            record.marks = marks
            record.checkedSHA256 = checkedSHA256
            try save()
        }

        mutating func markWriting(finalSHA256: String) throws {
            record.phase = .writing
            record.finalSHA256 = finalSHA256
            try save()
        }

        /// Before the call abandons its lock having written nothing. Best effort.
        mutating func markAbandoned() {
            record.phase = .abandoned
            try? save()
        }

        /// After the call abandoned its lock without writing back what git changed: the lock is no longer the app's
        /// (never removed by recovery), and the record says so. Best effort.
        mutating func markKept() {
            record.lock = nil
            record.kept = true
            try? save()
        }

        /// The outcome is durable (the caller synced what it wrote): the record, then the `.live` file, go.
        func closeRemovingRecord() {
            #if !os(Windows)
            _ = unlinkat(folder, record.copyName + ".json", 0)
            _ = unlinkat(folder, record.copyName + ".live", 0)
            #endif
            closeLeavingRecord()
        }

        /// The descriptors close (which releases the `.live` lock); the files stay for the next call or launch.
        func closeLeavingRecord() {
            HostGitDescriptorFiles.close(live)
            HostGitDescriptorFiles.close(folder)
        }
    }

    enum Read {
        case missing
        case damaged
        /// Written by a build with another record version: never acted on, never removed here.
        case otherVersion
        case record(Record)
    }

    enum Hold {
        /// A running call holds the record.
        case live
        /// The record is this caller's to settle; the `.live` descriptor (nil when there was no `.live` file) is held.
        case held(Int32?)
    }

    /// `<dataRoot>/host-git/index-journal`, created 0700, canonical; nil when the data root or the folder lies inside an
    /// agent-writable root (the copy folder's rule).
    /// Round 6i (SP-S16, H3-D187): every spelling, as `HostGitStaging.copyDirectory`.
    static func directory(dataRoot: URL, trust: HostGitTrustSnapshot) throws -> String? {
        if AgentWritableFolders.contains(dataRoot.path, trust: trust) { return nil }
        let path = dataRoot
            .appendingPathComponent("host-git", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
            .path
        try FileManager.default.createDirectory(
            atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let canonical = HostGitStaging.canonicalPath(path)
        if AgentWritableFolders.contains(path, trust: trust) || AgentWritableFolders.contains(canonical, trust: trust) {
            return nil
        }
        return canonical
    }

    /// The copy names the journal folder at `path` has a record or a `.live` file for (the sweep keeps their copies).
    static func recordedCopyNames(in path: String) -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return Set(names.compactMap { HostGitStaging.copyName(of: $0) })
    }

    /// The record names (`<UUID>.json`, by bytes) in the journal folder at `path`, sorted.
    static func recordNames(_ path: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        return names.compactMap { entry -> String? in
            guard let copy = HostGitStaging.copyName(of: entry), HostPathBytes.same(entry, copy + ".json") else {
                return nil
            }
            return copy
        }.sorted()
    }

    #if !os(Windows)
    /// The journal folder opened without following a link, owned by this user, and with no group or other access (set
    /// so when this user owns it). Throws otherwise.
    static func openFolder(_ path: String) throws -> Int32 {
        let folder = try HostGitDescriptorFiles.openDirectory(path, expected: nil)
        var info = stat()
        guard fstat(folder, &info) == 0, info.st_uid == geteuid() else {
            HostGitDescriptorFiles.close(folder)
            throw SessionFileOpen.Failure(code: EACCES)
        }
        if info.st_mode & 0o077 != 0, fchmod(folder, 0o700) != 0 {
            HostGitDescriptorFiles.close(folder)
            throw SessionFileOpen.Failure(code: EACCES)
        }
        return folder
    }
    #endif

    /// Starts the call's record: the `.live` file created and locked, then the record written in phase `locked` with the
    /// lock's identity. Nil on Windows. Throws when the journal cannot be written (the call then fails before its body).
    static func begin(
        folder path: String, copyName: String, repositoryKey: String, commonDirectory: String,
        commonDirectoryIdentity: SessionFileOpen.Identity?, workTree: String, gitDirectory: String,
        gitDirectoryIdentity: SessionFileOpen.Identity, objectFormat: HostGitObjectFormat, lockDescriptor: Int32
    ) throws -> Entry? {
        #if os(Windows)
        return nil
        #else
        let folder = try openFolder(path)
        let liveName = copyName + ".live"
        let live = openat(folder, liveName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard live >= 0 else {
            let code = errno
            HostGitDescriptorFiles.close(folder)
            throw SessionFileOpen.Failure(code: code)
        }
        guard flock(live, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            HostGitDescriptorFiles.close(live)
            _ = unlinkat(folder, liveName, 0)
            HostGitDescriptorFiles.close(folder)
            throw SessionFileOpen.Failure(code: code)
        }
        let lock = SessionFileOpen.identity(ofDescriptor: lockDescriptor).map {
            LockStamp(device: $0.device, inode: $0.inode)
        }
        let gitDirectoryBytes = Array(gitDirectory.utf8)
        let entry = Entry(folder: folder, live: live, record: Record(
            version: currentVersion, repositoryKey: repositoryKey, commonDirectory: Array(commonDirectory.utf8),
            commonDirectoryDevice: commonDirectoryIdentity?.device, commonDirectoryInode: commonDirectoryIdentity?.inode,
            workTree: Array(workTree.utf8), gitDirectory: gitDirectoryBytes,
            gitDirectoryDevice: gitDirectoryIdentity.device, gitDirectoryInode: gitDirectoryIdentity.inode,
            indexPath: gitDirectoryBytes + Array("/index".utf8), objectFormat: objectFormat.rawValue,
            copyName: copyName, createdAt: Date().timeIntervalSince1970, phase: .locked, lock: lock, index: nil,
            marks: nil, checkedSHA256: nil, finalSHA256: nil, kept: false))
        do {
            try entry.save()
        } catch {
            entry.closeRemovingRecord()
            throw error
        }
        return entry
        #endif
    }

    /// `record` as JSON into `<copy name>.json`, atomically (temporary file, `fsync`, rename; a new file is 0600).
    static func save(_ record: Record, in folder: Int32) throws {
        let data = try JSONEncoder().encode(record)
        try HostGitDescriptorFiles.replaceFile(named: record.copyName + ".json", in: folder, contents: data)
    }

    #if !os(Windows)
    /// Takes `<name>.live`'s lock without waiting: `.live` when a running call holds it (or it is not a file this can
    /// lock), else `.held` with the descriptor, or with nil when there is no `.live` file.
    static func hold(_ name: String, in folder: Int32) -> Hold {
        let descriptor = openat(folder, name + ".live", O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return errno == ENOENT ? .held(nil) : .live }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            HostGitDescriptorFiles.close(descriptor)
            return .live
        }
        return .held(descriptor)
    }

    static func release(_ live: Int32?) {
        if let live { HostGitDescriptorFiles.close(live) }
    }

    /// The record `<name>.json`, bounded; `.damaged` when it does not decode or fails `isValid`.
    static func readRecord(_ name: String, in folder: Int32) -> Read {
        let data: Data
        do {
            data = try HostGitDescriptorFiles.readRegularFile(named: name + ".json", in: folder, limit: recordLimit)
        } catch let failure as SessionFileOpen.Failure where failure.isMissing {
            return .missing
        } catch {
            return .damaged
        }
        // A record of another version (a newer build sharing the data root) is that build's to settle: left alone.
        if let stated = try? JSONDecoder().decode(StatedVersion.self, from: data), stated.version != currentVersion {
            return .otherVersion
        }
        guard let record = try? JSONDecoder().decode(Record.self, from: data), isValid(record, name: name) else {
            return .damaged
        }
        return .record(record)
    }

    /// The one field every version of the record keeps.
    private struct StatedVersion: Decodable {
        let version: Int
    }

    /// The record's own shape: its version, its copy name the file's, an absolute git directory without NUL whose
    /// `index` is the recorded index path, a known object format, hashes of 64 lowercase hex digits.
    private static func isValid(_ record: Record, name: String) -> Bool {
        func isHex(_ text: String?) -> Bool {
            guard let text else { return true }
            return text.utf8.count == 64 && text.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }
        }
        return record.version == currentVersion
            && HostPathBytes.same(record.copyName, name) && HostGitStaging.copyName(of: name) == name
            && record.gitDirectory.first == HostPathBytes.slash && !record.gitDirectory.contains(0)
            && record.commonDirectory.first == HostPathBytes.slash && !record.commonDirectory.contains(0)
            && !record.workTree.contains(0)
            && record.indexPath == record.gitDirectory + Array("/index".utf8)
            && HostGitObjectFormat(rawValue: record.objectFormat) != nil
            && isHex(record.checkedSHA256) && isHex(record.finalSHA256)
    }

    /// The wrapper's step: every record of THIS git directory (path bytes and identity) that no running call holds.
    static func settle(
        journal path: String, copyFolder: String, gitDirectory: Int32, gitDirectoryPath: [UInt8],
        gitDirectoryIdentity: SessionFileOpen.Identity, commonDirectory: Int32?
    ) -> [HostGitIndexWriteBack.Outcome] {
        guard let folder = try? openFolder(path) else { return [] }
        defer { HostGitDescriptorFiles.close(folder) }
        func isThisRepository(_ record: Record) -> Bool {
            record.gitDirectory == gitDirectoryPath && record.gitDirectoryDevice == gitDirectoryIdentity.device
                && record.gitDirectoryInode == gitDirectoryIdentity.inode
        }
        var outcomes: [HostGitIndexWriteBack.Outcome] = []
        for name in recordNames(path) {
            // A first look without the hold: only this git directory's records are this call's to settle.
            guard case .record(let first) = readRecord(name, in: folder), isThisRepository(first) else { continue }
            guard case .held(let live) = hold(name, in: folder) else {
                outcomes.append(.deferred)
                continue
            }
            // Under the hold, read again: the record may have changed, or gone, just before its call ended.
            guard case .record(let record) = readRecord(name, in: folder), isThisRepository(record) else {
                release(live)
                continue
            }
            let outcome = resolve(
                record, gitDirectory: gitDirectory, commonDirectory: commonDirectory, copyFolder: copyFolder)
            finish(name, outcome: outcome, folder: folder, live: live, copyFolder: copyFolder)
            outcomes.append(outcome)
        }
        return outcomes
    }

    /// After `resolve`: a deferred record stays; any other is removed, then its copy and its `.live` file, and the hold
    /// ends. (Whatever `resolve` wrote is already synced.)
    static func finish(
        _ name: String, outcome: HostGitIndexWriteBack.Outcome, folder: Int32, live: Int32?, copyFolder: String
    ) {
        if outcome != .deferred {
            _ = unlinkat(folder, name + ".json", 0)
            HostGitStaging.removeCopy(named: name, in: copyFolder)
            _ = unlinkat(folder, name + ".live", 0)
        }
        release(live)
    }

    /// `.live` files with no record beside them (a kill between the two creates) that no call holds: removed.
    static func sweepLoneLiveFiles(_ path: String, folder: Int32) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        for entry in names {
            guard let copy = HostGitStaging.copyName(of: entry), HostPathBytes.same(entry, copy + ".live"),
                  !names.contains(where: { HostPathBytes.same($0, copy + ".json") }),
                  case .held(let live) = hold(copy, in: folder)
            else { continue }
            _ = unlinkat(folder, entry, 0)
            release(live)
        }
    }

    /// What one record of a call that no longer runs asks for, done in the repository whose git directory is open at
    /// `gitDirectory` (and common directory at `commonDirectory`, nil when the same or not opened). The rules:
    /// - `locked` or `abandoned`: git never ran on a copy, or the call had decided to write nothing: the app's own lock, if
    ///   still there, is removed (`released`), else nothing (`cleared`).
    /// - `writing` and `index` already holds the recorded final bytes: the rename had happened (`alreadyDone`).
    /// - `kept`: the call ended without writing what git changed: `rolledBack` (the index stays as it is).
    /// - git changed nothing (the copy is the checked copy, or neither existed), or the repository's marks did not move:
    ///   the index as it is matches HEAD; the own lock goes (`released` / `cleared`). The copy is not written, as a call
    ///   that throws there leaves it.
    /// - Otherwise the copy is written back only when it is intact (the recorded final hash when there is one, git's own
    ///   trailing hash and the full check, `GitIndexFile.isIntactCopy`) and `index` still has the identity recorded when
    ///   it was copied: through the app's own lock when it is still there (reopened by identity, emptied), else through a
    ///   new one (no wait); a foreign lock defers. The index is compared again under the lock. `completed`. When the copy
    ///   is missing or damaged or the index changed: `rolledBack`, the own lock removed, the index kept.
    /// A lock that is not provably the app's own (device and inode as recorded) is never removed.
    static func resolve(
        _ record: Record, gitDirectory: Int32, commonDirectory: Int32?, copyFolder: String
    ) -> HostGitIndexWriteBack.Outcome {
        let lock = LockFiles.state(in: gitDirectory, recorded: record.lock)
        func releaseOwnLock() -> HostGitIndexWriteBack.Outcome {
            lock == .own && LockFiles.removeOwn(in: gitDirectory, recorded: record.lock) ? .released : .cleared
        }
        switch record.phase {
        case .locked, .abandoned:
            return releaseOwnLock()
        case .prepared, .writing:
            break
        }
        if record.phase == .writing, let final = record.finalSHA256,
           IndexFiles.contentSHA256(in: gitDirectory) == final
        {
            _ = releaseOwnLock()
            return .alreadyDone
        }
        if record.kept {
            _ = releaseOwnLock()
            return .rolledBack
        }
        let copyPath = copyFolder + "/" + record.copyName
        let copy = try? SessionFileOpen.readRegularFile(copyPath, limit: GitIndexFile.readLimit)
        let copyHash = copy.map(sha256Hex)
        let gitChangedCopy: Bool
        if let copyHash {
            gitChangedCopy = copyHash != record.checkedSHA256
        } else {
            // No copy now: none was written and git made none (nothing changed), or the one written is gone (unknown).
            gitChangedCopy = record.checkedSHA256 != nil
        }
        guard gitChangedCopy else { return releaseOwnLock() }
        if let before = record.marks,
           before == RepositoryMarks.take(gitDirectory: gitDirectory, commonDirectory: commonDirectory)
        {
            return releaseOwnLock()
        }
        let unchanged = IndexFiles.state(in: gitDirectory) == EntryState(record.index)
        guard let copy, let copyHash, let format = HostGitObjectFormat(rawValue: record.objectFormat),
              record.finalSHA256 == nil || record.finalSHA256 == copyHash,
              GitIndexFile.isIntactCopy([UInt8](copy), format: format), unchanged
        else {
            if lock == .own { _ = LockFiles.removeOwn(in: gitDirectory, recorded: record.lock) }
            return .rolledBack
        }
        let descriptor: Int32
        switch lock {
        case .own:
            guard let reopened = LockFiles.reopenOwn(in: gitDirectory, recorded: record.lock) else { return .deferred }
            descriptor = reopened
        case .absent:
            guard let taken = try? HostGitDescriptorFiles.lock(named: "index", in: gitDirectory, retryFor: 0) else {
                return .deferred
            }
            descriptor = taken
        case .foreign:
            return .deferred
        }
        // Under the lock, once more: nobody wrote the index since the look above.
        guard IndexFiles.state(in: gitDirectory) == EntryState(record.index) else {
            HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: descriptor)
            return .rolledBack
        }
        do {
            try IndexFiles.writeBack(
                copy, modified: IndexFiles.stamp(path: copyPath), gitDirectory: gitDirectory,
                lockDescriptor: descriptor)
            return .completed
        } catch {
            HostGitDescriptorFiles.abandonLock(named: "index", in: gitDirectory, lockDescriptor: descriptor)
            return .rolledBack
        }
    }
    #endif
}

#if !os(Windows)
extension IndexWriteBackJournal.LockStamp {
    init(_ info: stat) {
        self.init(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino))
    }
}
#endif

/// A changed location (3.5.4, M5) found by the staging wrapper: LOG3 (`hostgit.location.changed`), the quarantine and
/// LOG6, and M5's notice, as the runner's after-call check does it; then the refusal to throw.
private struct LocationChangeReport: Sendable {
    /// `identity(of:)` returned nil: the location no longer has the shape `resolve` accepted. A LOG3 `what` value of the
    /// wrapper's own; deliberately not a case of `HostGitLocationChange`, which the resolver's comparison produces.
    static let shape = "shape"
    /// `<S>/config` names another object format than the one the copy was checked with (SF2): a format that parses and
    /// differs, never an unreadable file (SB: that refuses the commit without quarantine). A LOG3 `what` value of the
    /// wrapper's own, deliberately not a case of `HostGitLocationChange` (the resolver's comparison does not produce it).
    static let objectFormat = "object-format"

    let key: String
    let hash: String
    let commonDirectory: String
    let workTree: String

    /// `commonIdentity`: the baseline identity of C once it was taken (D7: the quarantine is also keyed by it); nil before
    /// that, when C's identity as `lstat` finds it now is recorded.
    func quarantine(what: String, commonIdentity: SessionFileOpen.Identity? = nil) -> HostGitRefusal {
        HostGitNotices.log("hostgit.location.changed repo=\(hash) verb=commit what=\(what)", dedupeKey: nil)
        HostGitQuarantine.add(repositoryHash: key, commonDirectory: commonDirectory, commonIdentity: commonIdentity)
        HostGitNotices.log("hostgit.quarantine repo=\(hash) cause=location", dedupeKey: nil)
        // Round 6d (groundwork (o)): the notice carries what changed as its detail code, LOG3's `what` value: a
        // `HostGitLocationChange` raw value, or the wrapper's own `shape` or `object-format` (fixed codes, never a path).
        HostGitNotices.post(HostGitNotice(
            kind: .identityChanged, commonDirectory: commonDirectory, workTree: workTree,
            redactedKeys: [], verb: "commit", detail: what))
        return HostGitRefusal.quarantined(repositoryHash: hash)
    }
}

/// LOG16 and the notice of a refusal (sections 3.13 and 3.10). Never an entry's name.
private struct StagingReport {
    let location: HostGitLocation
    let workTree: String
    let hash: String

    func refused(_ reason: HostGitIndexRefusal) -> HostGitIndexRefusal {
        HostGitNotices.log(
            "hostgit.index.refused repo=\(hash) reason=\(reason.rawValue)", dedupeKey: "\(hash)|\(reason.rawValue)")
        switch reason {
        case .locked:
            // As git's own "index.lock exists": the log line only.
            break
        case .dataRootExposed:
            // M11's reason "Nucleic's data folder is inside a sandboxed folder".
            post(.profileUnavailable, detail: reason.rawValue)
        case .splitIndex:
            // M10's split-index variant.
            post(.indexRefused, detail: reason.rawValue)
        case .entryName, .extensionNotAllowed, .format, .size:
            post(.indexRefused, detail: nil)
        case .interrupted:
            // Round 6d (F3): M32's rolled-back line was posted when the earlier write-back was settled (`recovered`);
            // the refusal itself is the log line only.
            break
        }
        return reason
    }

    /// Round 6d (F3): one earlier write-back of this index settled by the wrapper before its own lock (LOG line, and M32
    /// where something was done: `completed`, or `rolled-back` for an undone write-back or a removed stale lock).
    func recovered(_ outcome: HostGitIndexWriteBack.Outcome) {
        HostGitNotices.log(
            "hostgit.index.recovered repo=\(hash) site=call outcome=\(outcome.rawValue)", dedupeKey: nil)
        guard let detail = outcome.noticeDetail else { return }
        post(.indexRecovered, detail: detail)
    }

    private func post(_ kind: HostGitNotice.Kind, detail: String?) {
        HostGitNotices.post(HostGitNotice(
            kind: kind, commonDirectory: location.commonDirectory, workTree: workTree,
            redactedKeys: [], verb: "commit", detail: detail))
    }
}

// MARK: - The index format (git's Documentation/gitformat-index.adoc at v2.56.0)

/// One entry as pass 1 found it. In version 4 the name is the previous entry's name less `strip` bytes, then the
/// suffix `nameStart..<nameEnd`; otherwise `nameStart..<nameEnd` is the whole name. `bytes[nameEnd]` is its NUL.
private struct IndexEntryRecord {
    let mode: UInt32
    let stage: UInt16
    let nameStart: Int
    let nameEnd: Int
    let strip: Int
}

private struct IndexLayout {
    let version: Int
    let entries: [IndexEntryRecord]
    /// The offset just past the last entry: the header and the entries are copied verbatim up to here.
    let entriesEnd: Int
    let dropped: [String]
    /// The input had an `sdir` (always empty: one with a payload is refused); the copy re-emits it empty.
    let hasSparseDirectories: Bool

    private static let headerSize = 12
    private static let signature: [UInt8] = Array("DIRC".utf8)
    private static let link: [UInt8] = Array("link".utf8)
    private static let sdir: [UInt8] = Array("sdir".utf8)
    private static let endOfEntriesSignature: [UInt8] = Array("EOIE".utf8)

    /// `sdir` as git writes it: the signature and a size of 0, no payload.
    static let emptySparseDirectories: [UInt8] = sdir + [0, 0, 0, 0]

    /// git's `EOIE` extension (`write_eoie_extension`, `write_index_ext_header` in `read-cache.c`), signature and size
    /// included: the offset of the first extension (`entriesEnd`), then the hash, in `format`, of the 8-byte headers
    /// (signature and big-endian size) of the extensions before it, in order. The size is 4 plus the hash's length (24
    /// or 36), as git writes it.
    static func endOfIndexEntries(entriesEnd: Int, keptHeaders: [UInt8], format: HostGitObjectFormat) -> [UInt8] {
        let payloadSize = 4 + format.idLength
        var out = endOfEntriesSignature
        out.append(contentsOf: bigEndian32(UInt32(payloadSize)))
        // `entriesEnd` is below `GitIndexFile.readLimit` (512 MiB), so it fits git's 32-bit offset.
        out.append(contentsOf: bigEndian32(UInt32(entriesEnd)))
        out.append(contentsOf: trailer(over: keptHeaders, format: format))
        return out
    }

    private static func bigEndian32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    /// Pass 1: structure only, tolerating empty and unsorted names (a split index's main file, H3-D66).
    static func read(_ bytes: [UInt8], idLength: Int) -> Result<IndexLayout, HostGitIndexRefusal> {
        guard bytes.count <= GitIndexFile.readLimit else { return .failure(.size) }
        guard bytes.count >= headerSize + idLength, Array(bytes[0..<4]) == signature else { return .failure(.format) }
        let version = Int(be32(bytes, 4))
        guard (2...4).contains(version) else { return .failure(.format) }
        let count = Int(be32(bytes, 8))
        let contentEnd = bytes.count - idLength
        // ctime, mtime, dev, ino, mode, uid, gid, size (40 bytes), then the object id; the 16-bit flags follow.
        let flagsOffset = 40 + idLength
        let smallestEntry = version == 4 ? flagsOffset + 2 + 2 : (flagsOffset + 2 + 8) & ~7
        guard count <= (contentEnd - headerSize) / smallestEntry else { return .failure(.format) }

        var entries: [IndexEntryRecord] = []
        entries.reserveCapacity(count)
        var offset = headerSize
        var previousLength = 0
        for _ in 0..<count {
            let start = offset
            guard flagsOffset + 2 <= contentEnd - start else { return .failure(.format) }
            let mode = be32(bytes, start + 24)
            let flags = be16(bytes, start + flagsOffset)
            var nameStart = start + flagsOffset + 2
            if flags & 0x4000 != 0 {
                // Extended flags exist in versions 3 and 4 only; git knows intent-to-add and skip-worktree.
                guard version >= 3, nameStart + 2 <= contentEnd else { return .failure(.format) }
                guard be16(bytes, nameStart) & ~UInt16(0x6000) == 0 else { return .failure(.format) }
                nameStart += 2
            }
            var strip = 0
            if version == 4 {
                guard let decoded = varint(bytes, at: nameStart, end: contentEnd), decoded.value <= previousLength
                else {
                    return .failure(.format)
                }
                strip = decoded.value
                nameStart = decoded.next
            }
            guard nameStart <= contentEnd,
                  let nul = bytes[nameStart..<contentEnd].firstIndex(of: 0)
            else { return .failure(.format) }
            let suffixLength = nul - nameStart
            let fullLength = version == 4 ? previousLength - strip + suffixLength : suffixLength
            // The 12-bit length must match the name, or be 0xFFF for a longer one.
            let flagLength = Int(flags & 0x0FFF)
            if flagLength == 0x0FFF {
                guard fullLength >= 0x0FFF else { return .failure(.format) }
            } else {
                guard flagLength == fullLength else { return .failure(.format) }
            }
            if version == 4 {
                offset = nul + 1
            } else {
                // NUL-padded to a multiple of 8 bytes from the entry's start (one to eight NULs).
                let size = (nameStart - start + suffixLength + 8) & ~7
                guard size <= contentEnd - start else { return .failure(.format) }
                for padding in (nul + 1)..<(start + size) where bytes[padding] != 0 {
                    return .failure(.format)
                }
                offset = start + size
            }
            entries.append(IndexEntryRecord(
                mode: mode, stage: (flags >> 12) & 0x3, nameStart: nameStart, nameEnd: nul, strip: strip))
            previousLength = fullLength
        }

        let entriesEnd = offset
        var dropped: [String] = []
        var sparse = false
        while offset < contentEnd {
            guard contentEnd - offset >= 8 else { return .failure(.format) }
            let name = Array(bytes[offset..<(offset + 4)])
            let size = Int(be32(bytes, offset + 4))
            guard size <= contentEnd - offset - 8 else { return .failure(.format) }
            let block = offset..<(offset + 8 + size)
            if name == link { return .failure(.splitIndex) }
            if name[0] < 0x41 || name[0] > 0x5A {
                // Required (git refuses one it does not know): only `sdir` is kept. git writes it empty and reads no
                // content from it; a payload is bytes git's threaded load can be pointed at (SF1), so it refuses, and
                // so does a second `sdir`, which git never writes.
                guard name == sdir else { return .failure(.extensionNotAllowed) }
                guard size == 0, !sparse else { return .failure(.format) }
                sparse = true
            } else {
                dropped.append(printable(name))
            }
            offset = block.upperBound
        }
        return .success(IndexLayout(
            version: version, entries: entries, entriesEnd: entriesEnd, dropped: dropped,
            hasSparseDirectories: sparse))
    }

    /// Pass 2: modes and names, then the order. A refused name wins over an order failure.
    func checkEntries(_ bytes: [UInt8]) -> HostGitIndexRefusal? {
        var previous: [UInt8] = []
        var previousStage: UInt16 = 0
        var unsorted = false
        for (index, entry) in entries.enumerated() {
            var name: [UInt8]
            if version == 4 {
                name = Array(previous.prefix(previous.count - entry.strip))
                name.append(contentsOf: bytes[entry.nameStart..<entry.nameEnd])
            } else {
                name = Array(bytes[entry.nameStart..<entry.nameEnd])
            }
            var sparseDirectory = false
            switch entry.mode {
            case 0o100644, 0o100755, 0o120000, 0o160000:
                break
            case 0o040000 where hasSparseDirectories:
                sparseDirectory = true
                if name.last != IndexName.slash { return .entryName }
            default:
                // A mode git does not write (a directory only with `sdir`): not an index this parser can vouch for.
                return .format
            }
            if !GitIndexFile.isAllowedName(name, sparseDirectory: sparseDirectory) { return .entryName }
            if entry.mode == 0o120000, IndexName.hasDotGitmodulesComponent(name) { return .entryName }
            if index > 0, !Self.precedes(previous, previousStage, name, entry.stage) { unsorted = true }
            previous = name
            previousStage = entry.stage
        }
        return unsorted ? .format : nil
    }

    /// The names of the submodule entries (mode 160000, any stage) of an index file, version 4's prefix compression
    /// undone; nil when pass 1 refuses the file (N4: `beforeCommit` reads the copy as the body left it).
    static func gitlinkNames(_ bytes: [UInt8], idLength: Int) -> Set<[UInt8]>? {
        guard case .success(let layout) = read(bytes, idLength: idLength) else { return nil }
        var names: Set<[UInt8]> = []
        var previous: [UInt8] = []
        for entry in layout.entries {
            var name: [UInt8]
            if layout.version == 4 {
                name = Array(previous.prefix(previous.count - entry.strip))
                name.append(contentsOf: bytes[entry.nameStart..<entry.nameEnd])
            } else {
                name = Array(bytes[entry.nameStart..<entry.nameEnd])
            }
            if entry.mode == 0o160000 { names.insert(name) }
            previous = name
        }
        return names
    }

    /// git's `cache_name_stage_compare`: bytes, then length, then stage; strictly increasing.
    private static func precedes(_ a: [UInt8], _ stageA: UInt16, _ b: [UInt8], _ stageB: UInt16) -> Bool {
        if a == b { return stageA < stageB }
        return a.lexicographicallyPrecedes(b)
    }

    static func trailer(over bytes: [UInt8], format: HostGitObjectFormat) -> [UInt8] {
        switch format {
        case .sha1: return Array(Insecure.SHA1.hash(data: bytes))
        case .sha256: return Array(SHA256.hash(data: bytes))
        }
    }

    /// A signature as LOG17 may show it: four ASCII letters or digits, else its hex.
    private static func printable(_ signature: [UInt8]) -> String {
        let plain = signature.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        }
        if plain { return String(decoding: signature, as: UTF8.self) }
        return "0x" + signature.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
    }

    private static func be32(_ bytes: [UInt8], _ at: Int) -> UInt32 {
        let high = UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16
        let low = UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
        return high | low
    }

    private static func be16(_ bytes: [UInt8], _ at: Int) -> UInt16 {
        UInt16(bytes[at]) << 8 | UInt16(bytes[at + 1])
    }

    /// git's `decode_varint` (version 4 names): the value and the offset after it; nil when truncated or overflowing.
    private static func varint(_ bytes: [UInt8], at start: Int, end: Int) -> (value: Int, next: Int)? {
        var index = start
        guard index < end else { return nil }
        var byte = bytes[index]
        index += 1
        var value = UInt64(byte & 127)
        while byte & 128 != 0 {
            value += 1
            guard value < (1 << 48), index < end else { return nil }
            byte = bytes[index]
            index += 1
            value = (value << 7) + UInt64(byte & 127)
        }
        return (Int(value), index)
    }
}

/// git's `verify_path` per component, with `core.protectHFS` and `core.protectNTFS` on (`path.c`, `read-cache.c`).
private enum IndexName {
    static let slash: UInt8 = 0x2F
    static let backslash: UInt8 = 0x5C
    private static let dot: UInt8 = 0x2E
    private static let space: UInt8 = 0x20
    private static let colon: UInt8 = 0x3A
    private static let tilde: UInt8 = 0x7E
    private static let git: [UInt8] = Array("git".utf8)
    private static let gitmodules: [UInt8] = Array("gitmodules".utf8)
    private static let gitmodulesShortPrefix: [UInt8] = Array("gi7eba".utf8)
    /// The code points HFS+ ignores (`next_hfs_char`).
    private static let hfsIgnorable: Set<UInt32> = [
        0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x206A, 0x206B, 0x206C, 0x206D, 0x206E, 0x206F, 0xFEFF,
    ]

    /// Not empty, not `.` or `..`, and not `.git` in any spelling HFS+ or NTFS treats as `.git`.
    static func isAllowedComponent(_ component: ArraySlice<UInt8>) -> Bool {
        guard !component.isEmpty else { return false }
        if component.elementsEqual([dot]) || component.elementsEqual([dot, dot]) { return false }
        if isHFSDot(component, needle: git) { return false }
        if isNTFSDotGit(component) { return false }
        return true
    }

    /// `.gitmodules` as a link, in any spelling (`verify_dotfile`, `is_hfs_dotgitmodules`, `is_ntfs_dotgitmodules`).
    static func hasDotGitmodulesComponent(_ name: [UInt8]) -> Bool {
        name.split(separator: slash, omittingEmptySubsequences: false).contains { component in
            isHFSDot(component, needle: gitmodules)
                || isNTFSDotGeneric(component, name: gitmodules, shortPrefix: gitmodulesShortPrefix)
        }
    }

    /// `is_hfs_dot_generic`: `.` then the needle, ignoring HFS-ignorable code points, ASCII case-insensitive, then the
    /// end of the component. Malformed UTF-8 counts as the end, as in git; "malformed" is exactly what git's
    /// `pick_one_utf8_char` calls malformed (`pickOneUTF8`), U+FFFE and U+FFFF included (finding SF4).
    private static func isHFSDot(_ component: ArraySlice<UInt8>, needle: [UInt8]) -> Bool {
        let bytes = Array(component)
        var offset = 0
        // `next_hfs_char`: the next code point that HFS+ does not ignore; 0 at the end or at malformed input, after which
        // git reads no further (it has set its pointer to NULL), and neither does this.
        var stopped = false
        func next() -> UInt32 {
            while !stopped {
                guard let picked = pickOneUTF8(bytes, at: offset) else {
                    stopped = true
                    return 0
                }
                offset += picked.length
                if hfsIgnorable.contains(picked.value) { continue }
                return picked.value
            }
            return 0
        }
        guard next() == UInt32(dot) else { return false }
        for expected in needle {
            let scalar = next()
            guard scalar <= 127, lowercased(UInt8(scalar)) == expected else { return false }
        }
        return next() == 0
    }

    /// `is_ntfs_dotgit`: up to the first `:`, `.git` or `git~1` (any case) followed only by spaces and periods.
    private static func isNTFSDotGit(_ component: ArraySlice<UInt8>) -> Bool {
        let head = Array(component.prefix { $0 != colon })
        if head.count >= 4, caseInsensitiveEqual(head[0..<4], [dot] + git) {
            if head[4...].allSatisfy({ $0 == space || $0 == dot }) { return true }
        }
        if head.count >= 5, caseInsensitiveEqual(head[0..<5], Array("git~1".utf8)) {
            if head[5...].allSatisfy({ $0 == space || $0 == dot }) { return true }
        }
        return false
    }

    /// `is_ntfs_dot_generic`: `.<name>`, the 6-letter short name `~1` to `~4`, or the fall-back short name
    /// `<prefix>~<digits>`, each followed only by spaces and periods up to the end or a `:`.
    private static func isNTFSDotGeneric(_ component: ArraySlice<UInt8>, name: [UInt8], shortPrefix: [UInt8]) -> Bool {
        let bytes = Array(component)
        func at(_ index: Int) -> UInt8 { index < bytes.count ? bytes[index] : 0 }
        func onlySpacesAndPeriods(from start: Int) -> Bool {
            var index = start
            while true {
                let byte = at(index)
                index += 1
                if byte == 0 || byte == colon { return true }
                if byte != space && byte != dot { return false }
            }
        }
        if at(0) == dot, bytes.count >= 1 + name.count, caseInsensitiveEqual(bytes[1...name.count], name) {
            return onlySpacesAndPeriods(from: name.count + 1)
        }
        if bytes.count >= 8, caseInsensitiveEqual(bytes[0..<6], Array(name.prefix(6))), bytes[6] == tilde,
           (0x31...0x34).contains(bytes[7])
        {
            return onlySpacesAndPeriods(from: 8)
        }
        var index = 0
        var sawTilde = false
        while index < 8 {
            let byte = at(index)
            if byte == 0 { return false }
            if sawTilde {
                if !(0x30...0x39).contains(byte) { return false }
            } else if byte == tilde {
                index += 1
                if !(0x31...0x39).contains(at(index)) { return false }
                sawTilde = true
            } else if index >= 6 {
                return false
            } else if byte & 0x80 != 0 {
                return false
            } else if lowercased(byte) != shortPrefix[index] {
                return false
            }
            index += 1
        }
        return onlySpacesAndPeriods(from: 8)
    }

    /// git's `pick_one_utf8_char` (`utf8.c`) at `start`, reading as git reads a NUL-terminated string (a byte past the
    /// end is a NUL). Nil at the end and for everything git calls malformed: a byte that cannot start a sequence (a
    /// continuation byte, `F5` to `FF`), a missing or bad continuation byte, an overlong form (`C0`, `C1`, `E0 80`-`E0 9F`,
    /// `F0 80`-`F0 8F`), a surrogate (`ED A0`-`ED BF`), U+FFFE and U+FFFF (`EF BF BE`, `EF BF BF`; not the other
    /// noncharacters), and anything above U+10FFFF (`F4 90` and up). A NUL inside is the code point 0, as in git.
    private static func pickOneUTF8(_ bytes: [UInt8], at start: Int) -> (value: UInt32, length: Int)? {
        guard start < bytes.count else { return nil }
        func at(_ offset: Int) -> UInt8 { start + offset < bytes.count ? bytes[start + offset] : 0 }
        let first = at(0)
        if first < 0x80 { return (UInt32(first), 1) }
        if first & 0xE0 == 0xC0 {
            guard at(1) & 0xC0 == 0x80, first & 0xFE != 0xC0 else { return nil }
            return (UInt32(first & 0x1F) << 6 | UInt32(at(1) & 0x3F), 2)
        }
        if first & 0xF0 == 0xE0 {
            guard at(1) & 0xC0 == 0x80, at(2) & 0xC0 == 0x80,
                  !(first == 0xE0 && at(1) & 0xE0 == 0x80),
                  !(first == 0xED && at(1) & 0xE0 == 0xA0),
                  !(first == 0xEF && at(1) == 0xBF && at(2) & 0xFE == 0xBE)
            else { return nil }
            return (UInt32(first & 0x0F) << 12 | UInt32(at(1) & 0x3F) << 6 | UInt32(at(2) & 0x3F), 3)
        }
        if first & 0xF8 == 0xF0 {
            guard at(1) & 0xC0 == 0x80, at(2) & 0xC0 == 0x80, at(3) & 0xC0 == 0x80,
                  !(first == 0xF0 && at(1) & 0xF0 == 0x80),
                  !(first == 0xF4 && at(1) > 0x8F), first <= 0xF4
            else { return nil }
            let high = UInt32(first & 0x07) << 18 | UInt32(at(1) & 0x3F) << 12
            return (high | UInt32(at(2) & 0x3F) << 6 | UInt32(at(3) & 0x3F), 4)
        }
        return nil
    }

    /// git's `win32_has_dos_drive_prefix` (`compat/win32/path-utils.c`): one ASCII byte other than NUL, or one non-ASCII
    /// character (a lead byte and up to three bytes with the high bit set, as `subst` accepts any character), then `:`.
    /// git's `verify_path` refuses such a name on Windows, where it is an absolute path; so does `isAllowedName`, on
    /// Windows only (git's non-Windows `skip_dos_drive_prefix` is a no-op). Compiled everywhere, applied on Windows.
    static func hasDOSDrivePrefix(_ path: ArraySlice<UInt8>) -> Bool {
        let bytes = Array(path)
        func at(_ index: Int) -> UInt8 { index < bytes.count ? bytes[index] : 0 }
        if at(0) & 0x80 == 0 { return at(0) != 0 && at(1) == colon }
        var index = 1
        while index < 4, at(index) & 0x80 != 0 { index += 1 }
        return at(index) == colon
    }

    /// git's `is_valid_win32_path(path, 0)` (`compat/mingw.c`) with `core.protectNTFS` on, applied by `isAllowedName` on
    /// Windows only (the names it refuses are ordinary on APFS and ext4). Per `/`-separated component: no `:`, `<`, `>`,
    /// `"`, `|`, `?`, `*` or control byte (1 to 31); no `.` or space at the end, except a component of one or two `.`; and
    /// not a device name (`AUX`, `CON`, `CONIN$`, `CONOUT$`, `NUL`, `PRN`, `COM1`-`COM9`, `LPT0`-`LPT9`, any case)
    /// followed by optional spaces and then the end, `.` or `:`. The drive prefix git skips first is refused before this
    /// (on Windows, where both apply).
    static func isValidWin32Path(_ path: ArraySlice<UInt8>) -> Bool {
        for component in path.split(separator: slash, omittingEmptySubsequences: false) {
            let bytes = Array(component)
            if isWin32DeviceName(bytes) { return false }
            for byte in bytes {
                if (0x01...0x1F).contains(byte) || Array(":<>\"|?*".utf8).contains(byte) { return false }
            }
            // `preceding_space_or_period && (i != periods || periods > 2)`: a component of only periods is `.` or `..`.
            if let last = bytes.last, last == dot || last == space {
                let onlyPeriods = bytes.allSatisfy { $0 == dot }
                if !onlyPeriods || bytes.count > 2 { return false }
            }
        }
        return true
    }

    /// The device-name branch of `is_valid_win32_path`'s `segment_start`: the name, case-insensitive, then any number of
    /// spaces, then the end of the component, `.` or `:`. As in git, `COM` takes `1`-`9` and `LPT` any ASCII digit.
    private static func isWin32DeviceName(_ component: [UInt8]) -> Bool {
        func at(_ index: Int) -> UInt8 { index < component.count ? lowercased(component[index]) : 0 }
        func matches(_ word: String) -> Bool {
            Array(word.utf8).enumerated().allSatisfy { at($0.offset) == $0.element }
        }
        var length: Int
        if matches("aux") || matches("nul") || matches("prn") {
            length = 3
        } else if matches("com"), (0x31...0x39).contains(at(3)) {
            length = 4
        } else if matches("lpt"), (0x30...0x39).contains(at(3)) {
            length = 4
        } else if matches("con") {
            // `CONIN$` and `CONOUT$` first, as git tries them; a failed longer match falls back to `CON`.
            if matches("conin$") {
                length = 6
            } else if matches("conout$") {
                length = 7
            } else {
                length = 3
            }
        } else {
            return false
        }
        while at(length) == space { length += 1 }
        let next = at(length)
        return next == 0 || next == dot || next == colon || next == slash || next == backslash
    }

    private static func caseInsensitiveEqual(_ bytes: ArraySlice<UInt8>, _ expected: [UInt8]) -> Bool {
        bytes.count == expected.count && zip(bytes, expected).allSatisfy { lowercased($0) == lowercased($1) }
    }

    private static func lowercased(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 0x20 : byte
    }
}
