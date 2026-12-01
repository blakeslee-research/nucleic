import Foundation
import HydrangeaWorkspaces

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The scratch container's mounts (section 3.8).
///
/// Round 6d (review 10, the bytes review): every inside-test, prefix, cut and comparison of paths here works on the
/// UTF-8 bytes (`HostPathBytes`), never on `Character`s or Foundation's path API, so a requested share is never accepted
/// because of a prefix match without a separator or a slash hidden after a combining mark. Folds are per component
/// (`HostPathBytes.apfsFoldKey`), so a fold can never move a separator either.
enum ScratchContainerMounts {
    /// Why the mounts were refused (message M9 and its variants).
    enum Refusal: String, Error, Sendable, Equatable, CaseIterable {
        case noParentContainer, worktreeNotCovered, nestedRoot, pointerMismatch, gitEntryNotRegular
        case rootMoved, worktreeMoved
    }

    /// Section 3.8, steps 1 to 5 and 7.
    static func select(
        worktree: String, parent: ContainerSpec?, recordedProjectRoot: String?, trust: HostGitTrustSnapshot
    ) -> Result<[ContainerSpec.Mount], Refusal> {
        // Step 1: the tool is offered only to sandboxed sessions, so a missing parent spec is refused, never guessed.
        guard let parent else { return .failure(.noParentContainer) }

        // Step 2: the parent's mounts whose host path is an ancestor of, or equal to, the worktree or `<root>/.git`. Only
        // app records decide: the worktree (`run.worktree`), the parent's spec and the recorded project root. A path whose
        // `..` would climb above `/` (or that holds a NUL) has no lexical form and covers nothing.
        guard let tree = MountPath.lexical(worktree) else { return .failure(.worktreeNotCovered) }
        var targets = [tree]
        if let recordedProjectRoot, !recordedProjectRoot.isEmpty {
            guard let root = MountPath.lexical(recordedProjectRoot) else { return .failure(.worktreeNotCovered) }
            targets.append(MountPath.join(root, ".git"))
        }
        // Coverage (here and in step 3) is decided in one spelling on both sides, the trust snapshot's (H3, fix 4):
        // the bounded walk, which follows a link only above every agent-writable root (a user's own link to another
        // volume, macOS's `/var` -> `/private/var`) and refuses one below, then a per-component fold. The worktree is
        // recorded as the project names it, the parent's mounts as `SessionController.containerSpec` made them, so a
        // project behind a link above its root would otherwise never read as covered. A path the walk refuses covers
        // nothing and is covered by nothing. What is offered stays the parent's own mount, as it was.
        var candidates: [ContainerSpec.Mount] = []
        for mount in parent.mounts where !mount.host.isEmpty {
            guard let host = MountPath.lexical(mount.host) else { continue }
            guard targets.contains(where: { covers(host, $0, trust: trust) }) else { continue }
            // Round 6e (review C-12): the place inside the container is the parent's own for that mount (a chat
            // container places a project folder at its canonical spelling, which the store compares an agent's paths
            // with), so a path the agent names in its chat container names the same folder in the scratch container.
            // An empty or unnormalisable parent place falls back to the source, as before.
            let place = MountPath.lexical(mount.container) ?? host
            if let index = candidates.firstIndex(where: { HostPathBytes.same($0.host, host) }) {
                // The same host path twice: read-only wins (the first mount's place is kept).
                let readOnly = candidates[index].readOnly || mount.readOnly
                candidates[index] = ContainerSpec.Mount(
                    host: host, container: candidates[index].container, readOnly: readOnly)
                continue
            }
            // Step 7: each selected root is mounted at the parent's place for it, keeping the parent's `readOnly`.
            candidates.append(ContainerSpec.Mount(host: host, container: place, readOnly: mount.readOnly))
        }
        // A candidate nested inside another candidate is dropped: a nested root (a worktree base inside the project root)
        // can be renamed through the outer one. Whole components, by bytes.
        let selected = candidates.filter { candidate in
            !candidates.contains { other in HostPathBytes.isStrictlyInside(candidate.host, root: other.host) }
        }

        // Step 3, in the same spelling as step 2.
        guard selected.contains(where: { covers($0.host, tree, trust: trust) }) else {
            return .failure(.worktreeNotCovered)
        }

        // Step 4 (H3-D27): a selected root strictly inside another agent-writable root could be renamed by another
        // container between the check and the share.
        if selected.contains(where: { isNestedInAnotherRoot($0.host, trust: trust) }) {
            return .failure(.nestedRoot)
        }

        // Step 5: the worktree's pointer passes steps 4 and 5 of the location rule (3.5.1) against the recorded set.
        switch HostGitLocationResolver.checkWorkTree(tree, trust: trust) {
        case .success:
            break
        case .failure(let refusal):
            switch refusal {
            case .noRepository:
                // No `.git` at the worktree: there is no pointer to check and no git directory is mounted; the mounts
                // are the selected parent roots only (supervisor's answer, 2026-11-18).
                break
            case .gitEntryNotRegular:
                return .failure(.gitEntryNotRegular)
            case .pointerMismatch, .unsupportedLayout, .linkBelowRoot, .sharedObjectStore, .tooManyRefs, .tooManyPacks,
                 .reftable, .symbolicBranch, .separateGitDirectory, .lfsStoreTooLarge, .unreadableState, .readTimedOut:
                // The user sees one refusal for all of them (supervisor's answer, 2026-11-18; round 6d's six new causes
                // join it, failing closed).
                return .failure(.pointerMismatch)
            }
        }
        return .success(selected)
    }

    /// Step 4's comparison. The snapshot's roots are in the bounded-resolved form (links followed above the outermost
    /// root, so `/private/var/...` on macOS), while a selected root is the form the parent's spec carries; compared as
    /// they stand, a project below a link above its root would never read as nested. So the root is brought into the
    /// snapshot's form with the walk the snapshot itself resolves with. The mounts offered stay in the parent's form.
    /// A root that cannot be walked (a link or a non-directory below an enclosing root) lies below that root, so it counts
    /// as nested.
    private static func isNestedInAnotherRoot(_ host: String, trust: HostGitTrustSnapshot) -> Bool {
        guard let resolved = HostGitLocationResolver.linkFreePath(host, trust: trust) else { return true }
        return trust.isNestedInAnotherRoot(resolved)
    }

    /// Whether `path` is `host` or lies below it, compared as `select` compares coverage (steps 2 and 3): both sides in
    /// the trust snapshot's bounded-walk spelling, then component by component (cut at the byte `/`) under the APFS
    /// fold. False when either walk refuses. A session VM's working directory is held to its shares with this
    /// (`SessionController.vmSessionShares`).
    static func covers(_ host: String, _ path: String, trust: HostGitTrustSnapshot) -> Bool {
        MountPath.walkedTail(of: path, below: host, trust: trust) != nil
    }

    /// The components of `path` below the mount source `host`, both walked as `covers` walks them (round 6e: for a
    /// working directory spelled inside the mount's place in the container, `SessionController.chatContainerWorkdir`).
    /// Nil unless `covers(host, path)`.
    static func tail(of path: String, below host: String, trust: HostGitTrustSnapshot) -> [String]? {
        MountPath.walkedTail(of: path, below: host, trust: trust)
    }

    /// `path` spelled inside a mount's place in the container (round 6e): for the first of `mounts` whose source covers
    /// `path`, its `container` path plus the components of `path` below the source. Nil when none covers it.
    static func guestPath(
        _ path: String, inside mounts: [ContainerSpec.Mount], trust: HostGitTrustSnapshot
    ) -> String? {
        for mount in mounts {
            guard let container = MountPath.lexical(mount.container),
                  let tail = MountPath.walkedTail(of: path, below: mount.host, trust: trust)
            else { continue }
            return tail.reduce(container) { MountPath.join($0, $1) }
        }
        return nil
    }

    /// `path` spelled below the mount `host` as the mount spells it (round 6d): the components of `path` below `host`,
    /// both walked as `covers` walks them, appended to `host`'s own lexical bytes. Nil unless `covers(host, path)`. So a
    /// container's or a VM's working directory lies inside its share byte for byte, whatever spelling (a `/private`
    /// prefix, a user's link above the root, another Unicode form of the same folder on APFS) the record used.
    static func path(_ path: String, spelledInside host: String, trust: HostGitTrustSnapshot) -> String? {
        guard let lexicalHost = MountPath.lexical(host),
            let tail = MountPath.walkedTail(of: path, below: host, trust: trust)
        else { return nil }
        return tail.reduce(lexicalHost) { MountPath.join($0, $1) }
    }

    /// The source a container or VM may mount for `recorded`, a folder at or below `anchor` (round 6d, delta review 9
    /// F1): `anchor` is the project root as the user registered it, or a worktree base configured outside the project
    /// (its own anchor). Nil when the folder is reached through a link below `anchor`, or a component below `anchor` is
    /// not a directory, or `recorded` does not lie at or below `anchor` (whole components, by bytes), or `anchor` itself is
    /// reached through a link below an agent-writable root of `trust`.
    ///
    /// `anchor` is walked with `HostGitLocationResolver.linkFreePath` (links above every agent-writable root are the
    /// user's own and are followed; one below a root refuses); every component below it is then looked at with `lstat`,
    /// which never follows the entry itself, and must be a real directory. A missing component ends the walk: the rest is
    /// kept as recorded (a folder Nucleic has not created yet, such as a worktree base before the first chat), as the
    /// old mount did. The result is the very path that was checked, built from the walked anchor and the recorded
    /// components: the caller mounts THIS string, never a re-resolution of it.
    static func checkedMountSource(_ recorded: String, anchor: String, trust: HostGitTrustSnapshot) -> String? {
        guard let lexicalRecorded = MountPath.lexical(recorded),
            let lexicalAnchor = MountPath.lexical(anchor),
            let below = HostPathBytes.components(of: lexicalRecorded, below: lexicalAnchor),
            let walkedAnchor = HostGitLocationResolver.linkFreePath(lexicalAnchor, trust: trust)
        else { return nil }
        var built = walkedAnchor
        for (index, name) in below.enumerated() {
            let next = MountPath.join(built, name)
            switch MountPath.entryKind(next) {
            case .directory:
                built = next
            case .missing:
                return below[index...].reduce(built) { MountPath.join($0, $1) }
            case .other:
                return nil
            }
        }
        return built
    }

    /// Step 6, immediately before `ensureRunning`.
    ///
    /// Each mount is the chat's own container's mount, in the spelling `SessionController.containerSpec` gave it, so it
    /// must still resolve to itself (a link at a root is refused here: the bounded walk would follow it). The worktree is
    /// recorded as the project names it, possibly through a link of the user's above every root, so it is compared in the
    /// trust snapshot's bounded-walk spelling (H3, fix 5, .orchestra-notes/h3-g-fix-5.md): the walk, with every mount added
    /// to the roots, must succeed and equal the full resolution. A link below a root refuses in the walk, or the two
    /// differ. `trust` is what `select`'s callers pass, the process's current snapshot, so the three scratch start sites
    /// need no argument; the VM's share check passes its own (round 6d, delta review 9 T5).
    static func verifyAtMountTime(
        _ mounts: [ContainerSpec.Mount], worktree: String, trust: HostGitTrustSnapshot = HostGitTrust.current
    ) -> Refusal? {
        for mount in mounts where !MountPath.isUnmovedDirectory(mount.host) {
            return .rootMoved
        }
        if !MountPath.isUnmovedDirectoryWalked(worktree, mounts: mounts, trust: trust) { return .worktreeMoved }
        return nil
    }

    /// M9 and its variants.
    static func agentMessage(_ refusal: Refusal) -> String {
        let closing = " Nucleic mounts only the folders it created for this project."
        switch refusal {
        case .pointerMismatch:
            return "Container not created: this worktree's git pointer no longer points at the project's own git folder."
                + closing
        case .gitEntryNotRegular:
            return "Container not created: this worktree's .git is neither a file nor a folder, so Nucleic can't tell "
                + "which git folder it belongs to." + closing
        case .worktreeMoved:
            return "Container not created: this worktree was moved or replaced by a link after Nucleic checked it."
                + closing
        case .rootMoved:
            return "Container not created: a project folder was moved or replaced by a link after Nucleic checked it."
                + closing
        case .nestedRoot:
            return "Container not created: this project's folder lies inside another sandboxed folder, which another "
                + "container could rename." + closing
        case .worktreeNotCovered:
            return "Container not created: this worktree is not inside a folder this chat's container shares." + closing
        case .noParentContainer:
            return "Container not created: this chat doesn't run in a sandbox container, so there are no folders a new "
                + "container may share."
        }
    }
}

// MARK: - Private helpers

/// Lexical path arithmetic (absolute, normalised, whole components, all by bytes) and the check of step 6.
private enum MountPath {
    enum EntryKind { case directory, missing, other }

    /// `path` made absolute and normalised lexically by bytes (`HostPathBytes.lexical`: no `.`, `..` or empty
    /// components). Nil when a `..` would climb above `/` or the path holds a NUL: such a path names nothing the app
    /// records, and every caller treats nil as "covers nothing" or "moved" (fail closed; the old helper clamped at `/`).
    static func lexical(_ path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let absolute = path.utf8.first == 0x2F ? path : FileManager.default.currentDirectoryPath + "/" + path
        return HostPathBytes.lexical(absolute)
    }

    static func join(_ directory: String, _ name: String) -> String {
        HostPathBytes.same(directory, "/") ? "/" + name : directory + "/" + name
    }

    /// The components of `path` below `host` (the path's own bytes), both lexical, then walked
    /// (`HostGitLocationResolver.linkFreePath`, the snapshot's bounded walk); compared component by component under the
    /// APFS fold (`HostPathBytes.apfsFoldKey`: canonical decomposition, ASCII and simple case folding). Nil when either
    /// walk refuses (a link or a missing or non-directory component below an agent-writable root) or `path` does not
    /// lie at or below `host`. The fold is case-insensitive even on a case-sensitive volume: it can only make a parent's
    /// mount read as covering, never add a folder the parent does not mount (S5-4 of delta review 9).
    static func walkedTail(of path: String, below host: String, trust: HostGitTrustSnapshot) -> [String]? {
        guard let lexicalPath = lexical(path), let lexicalHost = lexical(host),
            let walkedPath = HostGitLocationResolver.linkFreePath(lexicalPath, trust: trust),
            let walkedHost = HostGitLocationResolver.linkFreePath(lexicalHost, trust: trust)
        else { return nil }
        let pathParts = HostPathBytes.components(walkedPath, omittingEmpty: true)
        let hostParts = HostPathBytes.components(walkedHost, omittingEmpty: true)
        guard pathParts.count >= hostParts.count,
            zip(hostParts, pathParts).allSatisfy({ HostPathBytes.apfsFoldKey($0) == HostPathBytes.apfsFoldKey($1) })
        else { return nil }
        return Array(pathParts.dropFirst(hostParts.count))
    }

    /// What `lstat` finds at `path` (the entry itself, never a link's target).
    static func entryKind(_ path: String) -> EntryKind {
        #if os(Windows)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return .missing }
        return isDirectory.boolValue ? .directory : .other
        #else
        let kind: EntryKind? = HostPathBytes.withKernelPath(path) { pointer -> EntryKind in
            var info = stat()
            guard lstat(pointer, &info) == 0 else { return errno == ENOENT ? .missing : .other }
            return (info.st_mode & S_IFMT) == S_IFDIR ? .directory : .other
        }
        return kind ?? .other
        #endif
    }

    /// Whether a path as recorded and the same path as `realpath` gives it name the same entry. On Darwin by Swift's
    /// `==` (canonical equivalence): APFS and HFS+ keep one name per folder whatever its Unicode form, and `realpath`
    /// answers with the disk's bytes, which can be another form of the recorded name (a byte comparison would refuse
    /// such an honest project). Elsewhere by bytes (`HostPathBytes.same`): on ext4 two forms are two folders, and a link
    /// `café` (NFC) to a sibling `café` (NFD) must not pass.
    static func sameEntry(_ recorded: String, _ resolved: String) -> Bool {
        #if canImport(Darwin)
        return recorded == resolved
        #else
        return HostPathBytes.same(recorded, resolved)
        #endif
    }

    /// The worktree's check at mount time: its bounded walk (`HostGitLocationResolver.linkFreePath`: links followed above
    /// every agent-writable root, none below) succeeds and equals `realpath` of it, and it is a directory. The roots of
    /// the walk are the snapshot's and every mount's own folder (in the spelling it was given and fully resolved), so a
    /// link planted below a mount refuses even before the snapshot holds the project (more roots only refuse more). A
    /// link of the user's above the project is followed and equals its resolution, so it passes; this also covers
    /// macOS's `/var` -> `/private/var`, which the walk follows, so the old `/private` allowance has no work left here.
    static func isUnmovedDirectoryWalked(
        _ path: String, mounts: [ContainerSpec.Mount], trust: HostGitTrustSnapshot
    ) -> Bool {
        guard let expected = lexical(path) else { return false }
        let mountRoots = mounts.filter { !$0.host.isEmpty }.flatMap { mount -> [String] in
            guard let host = lexical(mount.host) else { return [] }
            return [host] + (realPath(host).map { [$0] } ?? [])
        }
        let walkTrust = HostGitTrustSnapshot(
            recordedCommonDirectories: trust.recordedCommonDirectories,
            agentWritableRoots: trust.agentWritableRoots + mountRoots,
            exemptCommonDirectories: trust.exemptCommonDirectories)
        guard let walked = HostGitLocationResolver.linkFreePath(expected, trust: walkTrust),
            let resolved = realPath(expected), sameEntry(walked, resolved)
        else { return false }
        return entryKind(resolved) == .directory
    }

    /// `realpath(path)` equals the path as recorded, and it is a directory.
    static func isUnmovedDirectory(_ path: String) -> Bool {
        guard let expected = lexical(path), let resolved = realPath(expected) else { return false }
        #if canImport(Darwin)
        // macOS's `/var`, `/tmp` and `/etc` are links into `/private`, which `GitWorktreeManager.canonical` (Foundation's
        // `resolvingSymlinksInPath`) strips again, so a recorded path below one of them lacks the prefix. The difference
        // then lies in a link at `/`, which only an administrator can make. (Round 6d: a per-session container's project
        // mounts are now spelled as `realpath` spells them, so for those the first comparison holds.)
        let matches = sameEntry(expected, resolved) || sameEntry("/private" + expected, resolved)
        #else
        let matches = sameEntry(expected, resolved)
        #endif
        guard matches else { return false }
        return entryKind(resolved) == .directory
    }

    /// `realpath(3)`, called with the path's own bytes; nil when the path does not resolve or its answer is not UTF-8
    /// (such a name cannot equal any recorded path).
    private static func realPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        let answer: String?? = HostPathBytes.withKernelPath(path) { pointer -> String? in
            guard let resolved = realpath(pointer, nil) else { return nil }
            defer { free(resolved) }
            let length = strlen(resolved)
            return resolved.withMemoryRebound(to: UInt8.self, capacity: length) { bytes in
                HostPathBytes.validUTF8(UnsafeBufferPointer(start: bytes, count: length))
            }
        }
        return answer ?? nil
        #endif
    }
}
