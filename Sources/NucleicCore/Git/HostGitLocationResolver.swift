import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Where host git looks: the pointer rule (section 3.5).
enum HostGitLocationResolver {
    static let pointerReadLimit = 4096

    /// Section 3.5.1. `.success(nil)`: no location is needed or none exists outside every agent-writable root.
    static func resolve(
        cwd: String, args: [String], callerEnvironment: [String: String], trust: HostGitTrustSnapshot
    ) -> Result<HostGitLocation?, HostGitLocationRefusal> {
        let call = ResolverCall(args)
        // Step 2: `clone`, `init` and `version` need no location; neither does a call with no verb (`git --version`,
        // `git --exec-path`), which reads no repository. `ls-remote` resolves like any other verb, whatever its operand: its
        // remote can come from the repository's own config (`branch.<b>.remote`), and git sets `ls-remote` up "gently", so
        // without a location it would find a repository from the working directory by itself, through a planted `.git` file.
        if call.needsNoLocation {
            return .success(nil)
        }
        let result = locateCall(call, cwd: cwd, callerEnvironment: callerEnvironment, trust: trust)
        // Step 5b's walk of every ref and reflog (fix round 4, D5), only for a verb that updates refs other than the current
        // branch, and only inside an agent-writable root (as the rest of step 5b). The identity taken for the same call
        // (`identity(of:forCall:)`, given the same argument list) walks again and records it, and the after-call check
        // walks again when it did.
        guard case .success(.some(let location)) = result,
              call.updatesOtherRefs || call.readsEveryAdminDirectory, ResolverInside.lies(location, trust: trust)
        else {
            return result
        }
        // Round 6d (item 2): a link or a special file is `linkBelowRoot`; more entries than `refEntryLimit` is
        // `tooManyRefs`, whose text gives `git pack-refs --all` (honest-use review T1, H2-4).
        if call.updatesOtherRefs, let refusal = ResolverRefs.check(location) { return .failure(refusal) }
        // Round 6f (review RB, RB-1 (b); H3-D130): the ref an `update-ref` names is checked as `HEAD`'s target is (the
        // chain of `<C>/<ref>` and `<C>/logs/<ref>`, and no `ref:` in its loose file); an operand that is neither `HEAD`
        // nor a well-formed `refs/…` name, `--stdin` or an unknown option refuses. The walk above does not see a regular
        // file that holds `ref: <another ref>`, which git follows (without `--no-deref`).
        guard let namedRefs = call.updateRefNames(linkedWorktree: location.isLinkedWorktree) else {
            return .failure(.linkBelowRoot)
        }
        if !namedRefs.isEmpty,
           case .failure(let refusal) = ResolverNames.inspect(location, alsoTarget: nil, alsoRefs: namedRefs)
        {
            return .failure(refusal)
        }
        // Round 6e (item 1's audit): the `worktree` verbs read every admin directory below `<C>/worktrees`
        // (`ResolverNames.adminDirectoriesHoldNoLink`); `worktree list` runs without a profile.
        if call.readsEveryAdminDirectory, !ResolverNames.adminDirectoriesHoldNoLink(location) {
            return .failure(.linkBelowRoot)
        }
        // Round 6k (RJ1-1; H3-D219): the same verbs read other worktrees' `HEAD`, `gitdir` and `locked` whole; each is
        // bounded (`ResolverNames.adminStateFilesRefusal`). Reached only for `updatesOtherRefs` or `readsEveryAdminDirectory`
        // inside a root (the guard above); not part of the identity or the after-call walks.
        if let refusal = ResolverNames.adminStateFilesRefusal(location) { return .failure(refusal) }
        return result
    }

    /// Round 6d (item 8b): every entry below `<commonDirectory>/lfs`, at every depth, a real directory or a regular file
    /// (no link, FIFO or device), read through descriptors opened without following a link, within
    /// `HostGitLFS.storageEntryLimit` entries and 32 levels; true for an absent `lfs`. The descriptor walk of
    /// `ResolverRefs`. `HostGitLFS.storageHoldsNoLink` is this.
    static func lfsStorageHoldsNoLink(commonDirectory: String) -> Bool {
        lfsStorageCheck(commonDirectory: commonDirectory) == nil
    }

    /// Round 6e (review A2, A2-4c): the same walk, with what it found: nil when it holds; `lfsStoreTooLarge` (M34: the
    /// store is larger than Nucleic checks; `git lfs prune`) when it met more than `HostGitLFS.storageEntryLimit` entries
    /// before anything else; `linkBelowRoot` for a link, a FIFO, a device, a folder deeper than 32 levels or one that
    /// could not be read. One walk. Applies to any location: the caller decides whether it must run
    /// (`lfsStorageRefusal`, and the runner's LFS push step, which walks only inside roots).
    static func lfsStorageCheck(commonDirectory: String) -> HostGitLocationRefusal? {
        switch ResolverRefs.treeOutcome(commonDirectory, ["lfs"], limit: HostGitLFS.walkEntryLimit) {
        case .holds: return nil
        case .tooMany: return .lfsStoreTooLarge
        case .refused: return .linkBelowRoot
        }
    }

    /// Round 6e (review A2, A2-4): the ONE walk of `<C>/lfs` for a git call, by the runner, after the profile is built
    /// (so that it knows whether an LFS filter reaches git) and before the spawn. Nil, and no walk at all, unless all
    /// three hold:
    /// - the location lies inside an agent-writable root (`appliesInsideRootChecks`): outside every root nothing below
    ///   `lfs/` is an agent's, and a user's own store may be a link to another disk;
    /// - an LFS filter reaches git for this call (`filterReachesGit`, `HostGitLFS.filterReachesGit`): without one git
    ///   cannot start git-lfs, which is the only program that writes below `lfs/` (git itself never opens it);
    /// - the verb can run a filter (`HostGitLFS.callMayStartGitLFS(arguments)`): the pure object and ref queries never do.
    /// Otherwise the walk's finding (`lfsStorageCheck`). Nothing is remembered between calls: a cache keyed by path could
    /// be made stale by an agent within a call. The after-call check no longer walks `lfs/` (round 6d did, on every
    /// inspection): a link planted during the call is the known race, and the next call that can start git-lfs refuses.
    static func lfsStorageRefusal(
        for location: HostGitLocation, arguments: [String], filterReachesGit: Bool, trust: HostGitTrustSnapshot
    ) -> HostGitLocationRefusal? {
        guard filterReachesGit, HostGitLFS.callMayStartGitLFS(arguments),
              appliesInsideRootChecks(to: location, trust: trust)
        else { return nil }
        return lfsStorageCheck(commonDirectory: location.commonDirectory)
    }

    /// The names of the files that hold changes git set aside for an interrupted merge or rebase (an autostash), relative
    /// to the git directory `G` (round 6d, delta review 8 F1). The resolver checks their kinds (absent or a regular file,
    /// `ResolverNames`); the runner's gate (another file) refuses a merge or commit while one exists.
    static let autostashFileNames = ["MERGE_AUTOSTASH", "rebase-merge/autostash", "rebase-apply/autostash"]

    /// Whether the location checks that apply only inside an agent-writable root (step 5b) apply to `location`: it lies
    /// inside a root of `trust` or of the process's current snapshot, or an earlier `resolve` of this process found its
    /// common directory inside one (`ResolverInside`). The profile builder asks it before it carries a value only a
    /// location outside every root may keep (round 6d, item 1: `extensions.refStorage`).
    static func appliesInsideRootChecks(to location: HostGitLocation, trust: HostGitTrustSnapshot) -> Bool {
        ResolverInside.lies(location, trust: trust) || ResolverInside.applies(to: location)
    }

    /// Steps 1 and 3 to 7 of `resolve`, after step 2.
    private static func locateCall(
        _ call: ResolverCall, cwd: String, callerEnvironment: [String: String], trust: HostGitTrustSnapshot
    ) -> Result<HostGitLocation?, HostGitLocationRefusal> {
        // Step 1: `-C`, `--git-dir`, `--work-tree` and the caller's `GIT_DIR`/`GIT_WORK_TREE` are checked by steps 3 to 5
        // as if they had been found. `GIT_CEILING_DIRECTORIES` is not honoured (step 3). Every path is cut at the byte
        // 0x2F (round 6d, item 12: `HostPathBytes`); one whose `..` would climb above `/`, or that holds a NUL, is refused
        // (the old normaliser clamped at `/`).
        guard var directory = ResolverPath.lexical(cwd) else { return .failure(.pointerMismatch) }
        for change in call.changeDirectories where !change.isEmpty {
            guard let changed = ResolverPath.lexicalJoin(directory, change) else { return .failure(.pointerMismatch) }
            directory = changed
        }
        // The file system's spelling (letter case, Unicode normal form) from here on, for every check, the identity and the
        // returned location, so that one repository yields one spelling (`ResolverSpelling`).
        directory = ResolverSpelling.respelled(directory)
        let gitDirectory = call.gitDirectory ?? callerEnvironment["GIT_DIR"].flatMap { $0.isEmpty ? nil : $0 }
        let workTree = call.workTree ?? callerEnvironment["GIT_WORK_TREE"].flatMap { $0.isEmpty ? nil : $0 }

        if let gitDirectory {
            guard let joined = ResolverPath.lexicalJoin(directory, gitDirectory) else { return .failure(.pointerMismatch) }
            var tree: String?
            if let workTree {
                guard let joinedTree = ResolverPath.lexicalJoin(directory, workTree) else {
                    return .failure(.pointerMismatch)
                }
                tree = ResolverSpelling.respelled(joinedTree)
            }
            return explicitLocation(
                gitDirectory: ResolverSpelling.respelled(joined), workTree: tree, directory: directory, trust: trust
            ).map { Optional($0) }
        }
        if let workTree {
            // The process still starts in `directory`, so step 3 applies to it as well.
            guard ResolverWalk.linkFree(directory, index: trust.rootIndex) != nil,
                  let joinedTree = ResolverPath.lexicalJoin(directory, workTree)
            else {
                return .failure(.pointerMismatch)
            }
            return checkWorkTree(joinedTree, trust: trust).map { Optional($0) }
        }
        return discover(from: directory, trust: trust)
    }

    /// Steps 4 and 5 for a known work tree (used by the scratch mounts, section 3.8).
    static func checkWorkTree(_ workTree: String, trust: HostGitTrustSnapshot)
        -> Result<HostGitLocation, HostGitLocationRefusal>
    {
        // The link-free walk of step 3 applies to the given path too; no walk up: the work tree is known. The path is first
        // brought into the file system's spelling, as `resolve` does.
        guard let lexical = ResolverPath.lexical(workTree),
              let tree = ResolverWalk.linkFree(ResolverSpelling.respelled(lexical), index: trust.rootIndex)
        else {
            return .failure(.pointerMismatch)
        }
        let entry = ResolverFiles.entry(at: ResolverPath.join(tree, ".git"))
        if entry == .missing { return .failure(.noRepository) }
        return locate(workTree: tree, dotGit: entry, trust: trust)
    }

    /// Device and inode of C, T and W for `location`, taken at the check (section 3.5.4).
    ///
    /// Nil unless the location still has the shape `resolve` accepted (`checkShape`, the one check both use): a caller may
    /// take the identity some time after the check, and an entry swapped meanwhile must not become the baseline the
    /// after-call check compares against. The order is fixed: every value is recorded first, each kind from the same
    /// `lstat` that gives its identity, and the shape is checked after. With one swap, either it came before the recording,
    /// so the recorded state is the state checked here, or it came after, so the recorded state is the one `resolve`
    /// checked, and the swap persists into the after-call check, which sees it.
    ///
    /// `arguments` is the argument list of the git call this identity is the baseline for: the very list given to `resolve`
    /// for it (everything after `git`). For a verb that updates refs other than the current branch's
    /// (`ResolverCall.updatesOtherRefs`), inside an agent-writable root, the identity walks every ref and reflog again and
    /// records that it did, and `change(after:since:)` walks again exactly when the identity says so (fix round 5b). The
    /// argument list is passed, and not a decision (a flag), so that one rule, `ResolverCall.updatesOtherRefs`, decides in
    /// `resolve` and here: a caller cannot say "walk" for a call that needs none, nor "no walk" for a call `resolve` walked
    /// for; it can only pass another call than `resolve`'s, and the runner passes `resolve`'s own. The default, no argument
    /// list, means "no such call": a baseline for a read or for the app's own descriptor work, which runs no ref-updating
    /// verb itself (every git process is started by the runner, which passes its own call), so no walk.
    static func identity(of location: HostGitLocation, forCall arguments: [String] = []) -> HostGitLocationIdentity? {
        // 1. Record: C, T and W must be real directories in the very `lstat` that gives their identity.
        guard let common = ResolverFiles.lstatDirectory(location.commonDirectory) else { return nil }
        var admin: SessionFileOpen.Identity?
        var commondirContent: String?
        if location.isLinkedWorktree {
            guard let adminIdentity = ResolverFiles.lstatDirectory(location.gitDirectory),
                  case .text(let content) = ResolverFiles.readPointer(
                      ResolverPath.join(location.gitDirectory, "commondir")),
                  !content.isEmpty,
                  let named = ResolverPath.lexicalJoin(location.gitDirectory, content),
                  ResolverSpelling.names(named, location.commonDirectory)
            else { return nil }
            admin = adminIdentity
            commondirContent = content
        }
        var workTreeIdentity: SessionFileOpen.Identity?
        if let workTree = location.workTree {
            guard let identity = ResolverFiles.lstatDirectory(workTree) else { return nil }
            workTreeIdentity = identity
        }
        var children: [String: SessionFileOpen.Identity] = [:]
        for name in ResolverFiles.comparedChildren {
            let path = ResolverPath.join(location.commonDirectory, name)
            if let identity = ResolverFiles.lstatDirectory(path) {
                children[name] = identity
            } else if ResolverFiles.entry(at: path) != .missing {
                return nil   // step 5a: present, and not a real directory
            }
        }
        // The names git writes by name (`ResolverNames`), recorded by kind under keys relative to C, from the same reads
        // that check them: a link, a FIFO or a wrong kind there refuses here, so nothing hostile is ever recorded. Only
        // for a location inside an agent-writable root (fix round 3, `ResolverInside.applies`); the identity then carries
        // `ResolverNames.appliedKey`, and the after-call check applies step 5b exactly when that key is present.
        // The walk of every ref and reflog (fix round 4, D5) only when the call this is taken for (`arguments`) updates
        // other refs; the identity then carries `ResolverRefs.walkedKey`, and the after-call check walks again exactly when
        // that key is present.
        let walk = !arguments.isEmpty && ResolverCall(arguments).updatesOtherRefs
        // Round 6e: the walk of every admin directory below `<C>/worktrees` for a `worktree` verb, the same way.
        let walksAdmins = !arguments.isEmpty && ResolverCall(arguments).readsEveryAdminDirectory
        if ResolverInside.applies(to: location) {
            // Round 6f (RB-1 (b)): the ref an `update-ref` call names, checked and recorded under
            // `ResolverNames.namedRefKeyPrefix`, so the after-call check looks at it again; an operand `resolve` refused
            // gives no identity.
            let namedRefs: [String]
            if arguments.isEmpty {
                namedRefs = []
            } else {
                guard let refs = ResolverCall(arguments).updateRefNames(linkedWorktree: location.isLinkedWorktree) else {
                    return nil
                }
                namedRefs = refs
            }
            guard case .success(let names) = ResolverNames.inspect(location, alsoTarget: nil, alsoRefs: namedRefs)
            else { return nil }
            children.merge(names) { kept, _ in kept }
            children[ResolverNames.appliedKey] = ResolverNames.kindOnly
            if walk {
                guard ResolverRefs.holdNoLink(location) else { return nil }
                children[ResolverRefs.walkedKey] = ResolverNames.kindOnly
            }
            if walksAdmins {
                guard ResolverNames.adminDirectoriesHoldNoLink(location) else { return nil }
                children[ResolverNames.adminsWalkedKey] = ResolverNames.kindOnly
            }
        }
        // 2. Check, after the recording: the same checks `resolve` made before it returned this location (the names were
        // checked by the very reads that recorded them, so they are not read a second time).
        guard checkShape(location, names: false) == nil else { return nil }
        return HostGitLocationIdentity(
            common: common, admin: admin, commondirContent: commondirContent,
            workTree: workTreeIdentity, commonChildren: children)
    }

    /// Section 3.5.1 step 5a alone, for a builder of `S` and for `HostGitWorktreeAdmin` (nil when it passes).
    static func checkCommonDirectoryChildren(_ commonDirectory: String) -> HostGitLocationRefusal? {
        for name in ResolverFiles.directoryChildren {
            switch ResolverFiles.entry(at: ResolverPath.join(commonDirectory, name)) {
            case .missing, .directory: continue
            default: return .linkBelowRoot
            }
        }
        for name in ResolverFiles.fileChildren {
            switch ResolverFiles.entry(at: ResolverPath.join(commonDirectory, name)) {
            case .regular: continue
            case .missing:
                // `HEAD` must exist: without it git finds no repository here either.
                if name == "HEAD" { return .noRepository }
                continue
            default: return .linkBelowRoot
            }
        }
        return nil
    }

    /// Section 3.5.1 step 3's link-free walk alone: the path a process that opens `path` reaches, built component by
    /// component from `/`, in which no component at or below an agent-writable root of `trust` is a link. Used by the
    /// pointer fix-up and the relocator's repair (3.12.4), by the clone's destination check, by the container mounts and
    /// by the settings sheet (round 6d: other files call it; keep this contract).
    ///
    /// The contract, precisely:
    /// - **Input.** `path` absolute (a relative one is taken against the process's working directory). It is first made
    ///   lexical by bytes (`HostPathBytes`: cut at 0x2F only, `.` dropped, `..` pops the previous component); a `..` that
    ///   would climb above `/`, or a NUL, gives nil.
    /// - **The anchor.** Each agent-writable root of `trust` (`agentWritableRoots`). A component is "below the anchor"
    ///   when the path built BEFORE it (its parent, after the links followed so far) equals a root or lies below one,
    ///   compared in the APFS fold (`HostPathBytes.apfsFoldKey` on both sides, whole components by bytes; the fold can
    ///   only put more prefixes below a root, which is stricter). The root's own last component is therefore not below
    ///   the anchor: a root that is itself a link is followed (the trust snapshot lists roots in their walked form).
    /// - **Links above the anchor are accepted and followed** (at most 32 in all; a relative target is taken from the
    ///   link's folder, `..` in it popped as the kernel does; an absolute one restarts at `/`). A link whose target is not
    ///   valid UTF-8, is empty or cannot be read is not followed: nil. So `/var` and `/tmp` on macOS walk to `/private/…`.
    /// - **Below the anchor** every component must be a real directory (`lstat`, no link followed): a link, a regular
    ///   file, anything else, or a component that does not exist gives nil.
    /// - **Outside every root** a missing component, or one that is not a directory, is kept as written and the walk goes
    ///   on (nothing there is agent-writable; whoever opens it fails on it as git would).
    /// - **Result.** The walked path: absolute, lexical, every followed link replaced by its target, in the spelling it
    ///   was given (no letter case or normal form is changed: callers that compare it with `realpath` respell first). For
    ///   a path that does not exist yet: nil when its first missing component is below the anchor, else the existing part
    ///   walked and the missing tail appended as written. Never touches anything but `lstat` and `readlink`.
    static func linkFreePath(_ path: String, trust: HostGitTrustSnapshot) -> String? {
        guard let lexical = ResolverPath.lexical(path) else { return nil }
        return ResolverWalk.linkFree(lexical, index: trust.rootIndex)
    }

    /// Nil when unchanged (section 3.5.4).
    static func change(after location: HostGitLocation, since identity: HostGitLocationIdentity)
        -> HostGitLocationChange?
    {
        // `<T>/commondir` re-read, and no `commondir` planted in C.
        if location.isLinkedWorktree {
            // Byte for byte (N9 of delta review 2): Swift's `==` would take the other Unicode normal form of another folder
            // as the same content.
            guard case .text(let content) = ResolverFiles.readPointer(
                      ResolverPath.join(location.gitDirectory, "commondir")),
                  let then = identity.commondirContent, ResolverPath.sameBytes(content, then)
            else { return .commondir }
        }
        if ResolverFiles.entry(at: ResolverPath.join(location.commonDirectory, "commondir")) != .missing {
            return .commondir
        }
        if ResolverFiles.lstatIdentity(location.commonDirectory) != identity.common { return .commonIdentity }
        if location.isLinkedWorktree,
           ResolverFiles.lstatIdentity(location.gitDirectory) != identity.admin
        {
            return .adminIdentity
        }
        if location.workTree != nil || identity.workTree != nil {
            let now = location.workTree.flatMap { HostGitLocationIdentity.workTreeIdentity($0) }
            if now != identity.workTree { return .workTreeIdentity }
        }
        // No component of C, T or W is a link now (N1 of delta review 2): the `lstat`s above follow every component but
        // the last, so a link that took the place of an ancestor and leads to the same directory (a baseline taken through
        // it, after three swaps) passes them; `realpath` answers another path for it. Bytes, as `checkShape` compares.
        if !ResolverPath.sameBytes(ResolverFiles.realPath(location.commonDirectory), location.commonDirectory) {
            return .commonIdentity
        }
        if location.isLinkedWorktree,
           !ResolverPath.sameBytes(ResolverFiles.realPath(location.gitDirectory), location.gitDirectory)
        {
            return .adminIdentity
        }
        if let workTree = location.workTree, !ResolverPath.sameBytes(ResolverFiles.realPath(workTree), workTree) {
            return .workTreeIdentity
        }
        // The four children (step 5a): one present at the check must still be that entry; one absent then may have been
        // created by git during the call (`logs` on a first reflog write, `worktrees` on a first `worktree add`) and must be
        // a real directory. Only `worktrees` may disappear: git removes it once its last admin directory goes (`worktree
        // remove`, `worktree prune`). git never removes `objects`, `refs` or `logs`, so one of them gone is a change: it
        // was moved away during the call, perhaps for a link that has been removed again (S1 of review 2).
        for name in ResolverFiles.comparedChildren {
            let path = ResolverPath.join(location.commonDirectory, name)
            guard let now = ResolverFiles.lstatIdentity(path) else {
                if name != "worktrees", identity.commonChildren[name] != nil { return .commonChildIdentity }
                continue
            }
            if let then = identity.commonChildren[name] {
                if now != then { return .commonChildIdentity }
            } else if ResolverFiles.entry(at: path) != .directory {
                return .commonChildIdentity
            }
        }
        // The names git writes by name, by kind (`ResolverNames.changed`): a link directly inside G or C, a FIFO or another
        // wrong kind at a written name, a fixed directory gone, the alternates file appeared or changed. An honest rewrite
        // (a new inode) and a file that appeared or disappeared are not a change. Only when the identity applied step 5b
        // (fix round 3): the identity, not a snapshot read now, decides, so the two checks always agree.
        if identity.commonChildren[ResolverNames.appliedKey] != nil,
           ResolverNames.changed(location, since: identity.commonChildren)
        {
            return .commonChildIdentity
        }
        // The walk of every ref and reflog (fix round 4, D5), again, when the identity recorded it (a verb that updates
        // other refs): a link, a FIFO or another special file that appeared at any depth below `refs` or `logs/refs` is a
        // change, and so is a tree that grew past the walk's bounds.
        if identity.commonChildren[ResolverRefs.walkedKey] != nil, !ResolverRefs.holdNoLink(location) {
            return .commonChildIdentity
        }
        // Round 6e: the admin directories below `<C>/worktrees` again, when the identity walked them (a `worktree` verb).
        if identity.commonChildren[ResolverNames.adminsWalkedKey] != nil,
           !ResolverNames.adminDirectoriesHoldNoLink(location)
        {
            return .commonChildIdentity
        }
        return nil
    }

    // MARK: - Private: steps 3 to 7

    /// Step 3: inside an agent-writable root, `<directory>/.git` only; outside every root, the walk up from `directory`.
    /// Then steps 4 to 7.
    private static func discover(from directory: String, trust: HostGitTrustSnapshot)
        -> Result<HostGitLocation?, HostGitLocationRefusal>
    {
        guard let canonical = ResolverWalk.linkFree(directory, index: trust.rootIndex) else {
            return .failure(.pointerMismatch)
        }
        // The outermost agent-writable root that contains the directory, if any: inside one there is no walk up, and the
        // classification of a miss looks above it. Folded on both sides (S2 of review 2), as the walk's comparisons are;
        // whole components by bytes (round 6d). Outermost: the fewest bytes (a root that contains another is shorter).
        // Round 6h (wiring-C): the snapshot's index answers `roots.filter { isInside(folded(canonical), root: folded($0)) }
        // .min { $0.utf8.count < $1.utf8.count }` (the earliest root among equal byte counts) with one fold.
        let outermost = trust.outermostAgentWritableRoot(containing: canonical)

        var current: String? = canonical
        while let candidate = current {
            let entry = ResolverFiles.entry(at: ResolverPath.join(candidate, ".git"))
            if entry != .missing {
                return locate(workTree: candidate, dotGit: entry, trust: trust).map { Optional($0) }
            }
            // Inside an agent-writable root the work tree is the directory itself (fix round 3, rule (e) of the walk
            // analysis): no ancestor's `.git` is taken. An agent that deletes its worktree's `.git` file would otherwise
            // steer the app's commits, merges and pushes for that chat into the main checkout above it, and a nested
            // project's agent could reach the enclosing project's repository. Every app caller runs git at a work tree's
            // top (or at the parent of a `clone`, which needs no location).
            if outermost != nil { break }
            current = ResolverPath.parent(candidate)
        }

        if let outermost {
            // Inside an agent-writable root and no `.git` in the directory itself: a `.git` between it and the outermost
            // root is no repository for it either. Look on above the outermost root only to classify the miss.
            var above = ResolverPath.parent(outermost)
            while let candidate = above {
                if ResolverFiles.entry(at: ResolverPath.join(candidate, ".git")) != .missing {
                    return .failure(.unsupportedLayout)
                }
                above = ResolverPath.parent(candidate)
            }
            return .failure(.noRepository)
        }

        // Step 7, outside every agent-writable root: the directory is itself a bare repository, or there is no location.
        guard ResolverFiles.isBareRepository(canonical) else { return .success(nil) }
        let location = HostGitLocation(
            workTree: nil, gitDirectory: canonical, commonDirectory: canonical, isLinkedWorktree: false)
        return accept(location, trust: trust).map { Optional($0) }
    }

    /// Steps 4, 5, 5a and 6 for a work tree `W` whose `.git` entry `lstat` saw as `dotGit`.
    private static func locate(
        workTree: String, dotGit: ResolverFiles.Entry, trust: HostGitTrustSnapshot
    ) -> Result<HostGitLocation, HostGitLocationRefusal> {
        let located: Result<HostGitLocation, HostGitLocationRefusal>
        switch dotGit {
        case .regular:
            located = pointerFile(workTree: workTree, trust: trust)
        case .directory:
            located = mainCheckout(workTree: workTree, trust: trust)
        default:
            // Step 6: a link, a FIFO, a socket, a device.
            located = .failure(.gitEntryNotRegular)
        }
        // Step 5a ran in `checkShape`, inside `pointerFile` and `mainCheckout`.
        return located
    }

    /// Step 4: `<W>/.git` is a regular file.
    private static func pointerFile(workTree: String, trust: HostGitTrustSnapshot)
        -> Result<HostGitLocation, HostGitLocationRefusal>
    {
        let dotGit = ResolverPath.join(workTree, ".git")
        let inside = trust.isInsideAgentWritableRoot(workTree)
        let pointer = ResolverFiles.readPointer(dotGit)
        // The pointer's target as git reads it (`read_gitfile_gently`: `gitdir: ` then a path, relative to the folder of
        // the `.git` file), cut at bytes; nil when the file is no pointer.
        var target: String?
        if case .text(let content) = pointer {
            target = ResolverPath.pointerTarget(content, relativeTo: workTree).map(ResolverSpelling.respelled)
        }
        // A recorded common directory that is not a directory: the project folder is itself a linked worktree or a
        // submodule checkout (section 3.5.1, H3-D12). Asked of what the trust really records (`isRecordedInTrust`),
        // never of the DEBUG test prefixes: a prefix stands in for "this common directory is recorded" and says nothing
        // about a worktree's pointer file below it (fix round 6c, G1: under a prefix every linked worktree was refused).
        // Round 6d (honest-use review T2, H2-1): a project whose `.git` points at a git directory that is not a linked
        // worktree's admin directory (`git init --separate-git-dir`, a submodule's `.git/modules/<x>`) gets its own text,
        // `separateGitDirectory`; a pointer at `<X>/worktrees/<n>` (the project folder is a linked worktree) and an
        // unreadable pointer keep `unsupportedLayout`.
        if inside, isRecordedInTrust(dotGit, trust: trust) {
            if let target, ResolverPath.commonDirectory(ofAdmin: target) == nil { return .failure(.separateGitDirectory) }
            return .failure(.unsupportedLayout)
        }

        switch pointer {
        case .text: break
        case .notRegular: return .failure(.gitEntryNotRegular)
        case .unreadable: return .failure(.pointerMismatch)
        }
        guard let admin = target else { return .failure(.pointerMismatch) }
        guard let common = ResolverPath.commonDirectory(ofAdmin: admin) else {
            // Not a linked worktree's admin directory. Inside a root this is no layout the app runs git in: a worktree
            // whose pointer an agent rewrote keeps M3 (`pointerMismatch`). Outside every root (round 6d, item 3, H2-1)
            // the pointer is followed as git follows it: a separate git directory or a submodule's git directory.
            if inside { return .failure(.pointerMismatch) }
            return separateGitDirectory(workTree: workTree, target: admin, trust: trust)
        }
        if inside, !isRecorded(common, trust: trust) { return .failure(.pointerMismatch) }
        let location = HostGitLocation(
            workTree: workTree, gitDirectory: admin, commonDirectory: common, isLinkedWorktree: true)
        return accept(location, trust: trust)
    }

    /// Round 6d, item 3 (honest-use review H2-1): `<W>/.git` is a pointer to `target`, a git directory that is not
    /// `<C>/worktrees/<name>`, and `W` lies outside every agent-writable root (the user's own repository: a project made
    /// with `git init --separate-git-dir` or `git clone --separate-git-dir`, or a submodule checkout whose git directory
    /// is `<superproject>/.git/modules/<x>`). git follows the pointer and uses `target` as its git directory; so does this.
    /// What is still checked there:
    /// - `target` walked by the link-free walk (links above every root followed, none below one) and respelled, so the
    ///   location names it as `realpath` does;
    /// - `target` lies outside every agent-writable root as well; one inside a root is refused `separateGitDirectory`
    ///   (an agent could have written it: in a project agents can change the app runs git only where `.git` is the
    ///   project's own folder);
    /// - `target` is a git directory by git's own test (`is_git_directory`: `HEAD` a regular file, `objects` and `refs`
    ///   real directories) and holds no `commondir` (a linked worktree's admin directory elsewhere is refused
    ///   `pointerMismatch`, as before);
    /// - then `accept`: `W` and `target` real directories whose `realpath` is themselves, step 5a on `target`
    ///   (`checkCommonDirectoryChildren`), and for a location inside a root step 5b (not reached: refused above).
    /// The location is `W`, with `target` as both its git directory and its common directory (`isLinkedWorktree` false).
    private static func separateGitDirectory(workTree: String, target: String, trust: HostGitTrustSnapshot)
        -> Result<HostGitLocation, HostGitLocationRefusal>
    {
        guard let walked = ResolverWalk.linkFree(target, index: trust.rootIndex) else {
            return .failure(.separateGitDirectory)
        }
        let git = ResolverSpelling.respelled(walked)
        if trust.isInsideAgentWritableRoot(git) || trust.isInsideAgentWritableRoot(target) {
            return .failure(.separateGitDirectory)
        }
        guard ResolverFiles.entry(at: git) == .directory else { return .failure(.noRepository) }
        guard ResolverFiles.isBareRepository(git) else {
            return ResolverFiles.entry(at: ResolverPath.join(git, "commondir")) == .missing
                ? .failure(.noRepository) : .failure(.pointerMismatch)
        }
        let location = HostGitLocation(
            workTree: workTree, gitDirectory: git, commonDirectory: git, isLinkedWorktree: false)
        return accept(location, trust: trust)
    }

    /// Step 5: `<W>/.git` is a directory.
    private static func mainCheckout(workTree: String, trust: HostGitTrustSnapshot)
        -> Result<HostGitLocation, HostGitLocationRefusal>
    {
        let common = ResolverPath.join(workTree, ".git")
        if trust.isInsideAgentWritableRoot(workTree), !isRecorded(common, trust: trust) {
            return .failure(.pointerMismatch)
        }
        let location = HostGitLocation(
            workTree: workTree, gitDirectory: common, commonDirectory: common, isLinkedWorktree: false)
        return accept(location, trust: trust)
    }

    /// The shape of a location, read from the file system now: every check of steps 4, 5, 5a and 6 that a later swap could
    /// undo. `resolve` runs it on every location before returning it, and `identity(of:)` runs it again after recording
    /// the values it returns (section 3.5.4, M1 of review 2: recording first, checking after), so the two accept exactly
    /// the same thing. Nil when it holds. What it does not check depends only on strings (whether `C` is recorded, how the
    /// location was found) and cannot change. Every comparison of two paths here is byte for byte (fix round 4, N9 of
    /// delta review 2): Swift's `==` takes the two Unicode normal forms as equal, which on a volume that keeps both (ext4)
    /// would let a link from one form to a folder named in the other pass `realpath(x) == x`.
    /// - `W` (when there is one), `C` and, for a linked worktree, `T` are real directories and `realpath` of each is
    ///   itself: no component of any of them is a link, which on macOS includes the `/private` spelling (the link-free walk
    ///   and `realpath` both give `/private/tmp/...`);
    /// - `<C>/commondir` is absent; a main checkout's git directory is `C`;
    /// - for a linked worktree: `T` is lexically `<C>/worktrees/<name>`, `<T>/commondir` resolves to `C`, and, when there is
    ///   a work tree, `<T>/gitdir` names `<W>/.git` (the back-link). An admin directory given by `--git-dir` or `GIT_DIR`
    ///   with no work tree (the reclaim `rev-parse`) has no back-link to check: its work tree may be gone;
    /// - step 5a: `checkCommonDirectoryChildren(C)`;
    /// - step 5b (fix round 2): the names git writes by name in G and C (`ResolverNames.inspect`), when `names` is true:
    ///   `accept` passes whether the location lies inside an agent-writable root (fix round 3: outside every root step 5b
    ///   does not apply), and `identity(of:)` passes false because it checks those names with the very reads that record
    ///   them, before it calls this.
    /// A pointer's content (`<T>/commondir`, `<T>/gitdir`) is compared with the location in the file system's spelling
    /// (`ResolverSpelling.names`): git wrote it in the spelling it was given.
    private static func checkShape(_ location: HostGitLocation, names: Bool) -> HostGitLocationRefusal? {
        let common = location.commonDirectory
        if let workTree = location.workTree {
            guard ResolverFiles.entry(at: workTree) == .directory,
                  ResolverPath.sameBytes(ResolverFiles.realPath(workTree), workTree)
            else { return .pointerMismatch }
        }
        guard ResolverFiles.entry(at: common) == .directory, ResolverPath.sameBytes(ResolverFiles.realPath(common), common),
              ResolverFiles.entry(at: ResolverPath.join(common, "commondir")) == .missing
        else { return .pointerMismatch }
        if location.isLinkedWorktree {
            let admin = location.gitDirectory
            guard ResolverPath.sameBytes(ResolverPath.commonDirectory(ofAdmin: admin), common),
                  ResolverFiles.entry(at: admin) == .directory,
                  ResolverPath.sameBytes(ResolverFiles.realPath(admin), admin)
            else { return .pointerMismatch }
            guard case .text(let commondir) = ResolverFiles.readPointer(ResolverPath.join(admin, "commondir")),
                  !commondir.isEmpty, let named = ResolverPath.lexicalJoin(admin, commondir),
                  ResolverSpelling.names(named, common)
            else { return .pointerMismatch }
            if let workTree = location.workTree {
                guard case .text(let gitdir) = ResolverFiles.readPointer(ResolverPath.join(admin, "gitdir")),
                      !gitdir.isEmpty, let backLink = ResolverPath.lexicalJoin(admin, gitdir)
                else { return .pointerMismatch }
                // The back-link names `<W>/.git`: its last component exactly, its folder in any spelling of `W`; every
                // component cut and compared by bytes (round 6d).
                guard ResolverPath.sameBytes(backLink, ResolverPath.join(workTree, ".git"))
                        || (ResolverPath.sameBytes(ResolverPath.components(ofAbsolute: backLink)?.last, ".git")
                            && ResolverPath.parent(backLink).map { ResolverSpelling.names($0, workTree) } == true)
                else { return .pointerMismatch }
            }
        } else if !ResolverPath.sameBytes(location.gitDirectory, common) {
            return .pointerMismatch
        }
        if let refusal = checkCommonDirectoryChildren(common) { return refusal }
        guard names else { return nil }
        if case .failure(let refusal) = ResolverNames.inspect(location, alsoTarget: nil) { return refusal }
        return nil
    }

    /// The last step of `resolve` for every location it returns: `checkShape`, with step 5b only when the location lies
    /// inside an agent-writable root of `trust` (fix round 3). A location found inside one is remembered as such
    /// (`ResolverInside`), before the check and whatever its outcome, so that `identity(of:)` and the after-call check
    /// apply step 5b to it even when the process's snapshot no longer lists that root.
    private static func accept(_ location: HostGitLocation, trust: HostGitTrustSnapshot)
        -> Result<HostGitLocation, HostGitLocationRefusal>
    {
        let inside = ResolverInside.lies(location, trust: trust)
        if inside { ResolverInside.remember(location) }
        if let refusal = checkShape(location, names: inside) { return .failure(refusal) }
        return .success(location)
    }

    /// Step 1 with an explicit git directory: the same checks as if it had been found, never trusted as given.
    private static func explicitLocation(
        gitDirectory: String, workTree: String?, directory: String, trust: HostGitTrustSnapshot
    ) -> Result<HostGitLocation, HostGitLocationRefusal> {
        let index = trust.rootIndex
        // The process still starts in `directory`, so step 3 applies to it as well.
        guard let canonicalDirectory = ResolverWalk.linkFree(directory, index: index),
              let git = ResolverWalk.linkFree(gitDirectory, index: index)
        else { return .failure(.pointerMismatch) }
        var tree: String?
        if let workTree {
            guard let canonicalTree = ResolverWalk.linkFree(workTree, index: index),
                  ResolverFiles.entry(at: canonicalTree) == .directory
            else { return .failure(.pointerMismatch) }
            tree = canonicalTree
        }
        let inside = trust.isInsideAgentWritableRoot(git)
            || trust.isInsideAgentWritableRoot(canonicalDirectory)
            || tree.map { trust.isInsideAgentWritableRoot($0) } == true

        switch ResolverFiles.entry(at: git) {
        case .directory: break
        case .missing: return .failure(.noRepository)
        default: return .failure(.gitEntryNotRegular)
        }

        let location: HostGitLocation
        if ResolverFiles.entry(at: ResolverPath.join(git, "commondir")) != .missing {
            // A linked worktree's admin directory. With an explicit work tree, `checkShape` checks the back-link to it as
            // well, as `identity(of:)` will; with none (the reclaim `rev-parse`) there is no back-link to check.
            guard let common = ResolverPath.commonDirectory(ofAdmin: git) else { return .failure(.pointerMismatch) }
            if inside, !isRecorded(common, trust: trust) { return .failure(.pointerMismatch) }
            location = HostGitLocation(
                workTree: tree, gitDirectory: git, commonDirectory: common, isLinkedWorktree: true)
        } else {
            if inside, !isRecorded(git, trust: trust) { return .failure(.pointerMismatch) }
            // The last component `.git` by bytes (round 6d: `hasSuffix("/.git")` compares clusters, and a folder name
            // ending in a prepended mark would merge with the slash).
            let derivedTree = ResolverPath.sameBytes(HostPathBytes.lastComponent(git), ".git")
                ? ResolverPath.parent(git) : nil
            location = HostGitLocation(
                workTree: tree ?? derivedTree, gitDirectory: git, commonDirectory: git, isLinkedWorktree: false)
        }
        return accept(location, trust: trust)
    }

    /// Section 3.2: a recorded common directory, the pending scope's `<root>/.git`, or (tests) a trusted prefix.
    ///
    /// Spelling (fix round 3, item 3): `commonDirectory` is in the file system's spelling (`resolve` respelled it). A
    /// recorded entry (or the pending root's `<root>/.git`) matches it exactly, or when the two fold alike (the snapshot's
    /// fold: the APFS fold, canonical decomposition then the full case fold) AND the entry, respelled by the rule of
    /// `ResolverSpelling`, is it. Unlike a
    /// comparison against the roots, where folding errs towards "inside" and so refuses more, a fold here would accept
    /// more; the respelling's condition (3) keeps it to one chain of real directories, so on a case-sensitive volume (two
    /// names, two folders) and through a link nothing more is accepted than before.
    private static func isRecorded(_ commonDirectory: String, trust: HostGitTrustSnapshot) -> Bool {
        if isRecordedInTrust(commonDirectory, trust: trust) { return true }
        #if DEBUG
        if HostGitTrust.testTrustedPrefixes.contains(where: {
            !$0.isEmpty && commonDirectory.utf8.starts(with: $0.utf8)
        }) {
            return true
        }
        #endif
        return false
    }

    /// `isRecorded` without the DEBUG test prefixes: the recorded set and the pending scope only. In a release build the
    /// two answer alike. The D12 check of `pointerFile` asks this one (fix round 6c, G1).
    private static func isRecordedInTrust(_ commonDirectory: String, trust: HostGitTrustSnapshot) -> Bool {
        // Byte for byte (fix round 4, N9): `Set.contains` compares by canonical equivalence, which on a volume that keeps
        // both Unicode normal forms would take a folder named in the other form for the recorded one.
        if trust.recordedCommonDirectories.contains(where: { ResolverPath.sameBytes($0, commonDirectory) }) { return true }
        // The fold as bytes (round 6d: `PathKey`, never `String ==`, which would merge normal forms again).
        let key = ResolverPath.foldKey(commonDirectory)
        func sameDirectory(_ entry: String) -> Bool {
            ResolverPath.foldKey(entry) == key && ResolverSpelling.names(entry, commonDirectory)
        }
        if trust.recordedCommonDirectories.contains(where: sameDirectory) { return true }
        if let pending = HostGitTrust.pending, let lexicalPending = ResolverPath.lexical(pending),
           let root = ResolverWalk.linkFree(lexicalPending, index: trust.rootIndex)
        {
            let pendingCommon = ResolverPath.join(root, ".git")
            if ResolverPath.sameBytes(pendingCommon, commonDirectory) || sameDirectory(pendingCommon) { return true }
        }
        return false
    }
}

// MARK: - Private helpers

/// The global options before the verb (section 3.5.1 steps 1 and 2).
private struct ResolverCall {
    var changeDirectories: [String] = []
    var gitDirectory: String?
    var workTree: String?
    var verb: String?
    /// The arguments after the verb.
    var operands: [String] = []

    /// The global options whose value is the next argument (as `GitCredentialPolicy.subcommand(of:)` reads them).
    private static let valueOptions: Set<String> = [
        "-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env",
    ]

    init(_ args: [String]) {
        var index = 0
        while index < args.count {
            let argument = args[index]
            // By bytes (round 6d, item 12): git reads a leading 0x2D as an option whatever follows it, and `hasPrefix`
            // compares clusters (`--git-dir=\u{301}x` does not start with `--git-dir=` as a String).
            guard HostPathBytes.startsWithDash(argument) else {
                verb = argument
                operands = Array(args[(index + 1)...])
                return
            }
            if Self.valueOptions.contains(where: { HostPathBytes.same($0, argument) }) {
                let value = index + 1 < args.count ? args[index + 1] : nil
                if HostPathBytes.same(argument, "-C") {
                    if let value { changeDirectories.append(value) }
                } else if HostPathBytes.same(argument, "--git-dir") {
                    gitDirectory = value
                } else if HostPathBytes.same(argument, "--work-tree") {
                    workTree = value
                }
                index += 2
                continue
            }
            if let value = Self.value(of: argument, option: "--git-dir=") {
                gitDirectory = value
            } else if let value = Self.value(of: argument, option: "--work-tree=") {
                workTree = value
            }
            index += 1
        }
    }

    /// The bytes of `argument` after `option` (`--name=`) when it starts with exactly those bytes.
    private static func value(of argument: String, option: String) -> String? {
        let bytes = Array(argument.utf8)
        let prefix = Array(option.utf8)
        guard bytes.starts(with: prefix) else { return nil }
        return String(decoding: bytes[prefix.count...], as: UTF8.self)
    }

    /// Round 6e (item 1's audit): the `worktree` verbs, which read every admin directory below `<C>/worktrees`
    /// (`ResolverNames.adminDirectoriesHoldNoLink`). By bytes.
    var readsEveryAdminDirectory: Bool {
        guard let verb else { return false }
        return HostPathBytes.same(verb, "worktree")
    }

    /// Step 2: no verb, `clone`, `init` or `version`. Never `ls-remote`, whatever its operand (M3 of review 2).
    var needsNoLocation: Bool {
        guard let verb else { return true }
        return ["clone", "init", "version"].contains { HostPathBytes.same($0, verb) }
    }

    /// The verbs that write refs or reflogs other than the current branch's and the stash's, which step 5b checks by
    /// name (fix round 4, D5): for these `resolve` walks every ref and reflog (`ResolverRefs`). The verb is the first
    /// argument after the global options, as git (and `GitCredentialPolicy.subcommand(of:)`) reads it; aliases never reach
    /// git from the repository (`alias.**` is never carried).
    /// - always: `push` and `fetch` (remote-tracking refs and their reflogs, by `remote.*.fetch`, which is carried), `pull`,
    ///   `branch`, `tag`, `update-ref`, `symbolic-ref`, `stash`, `notes`, `replace`; `checkout` and `switch` (a new branch by
    ///   `-b`/`-c`, or by the remote-branch guess, `checkout.guess` carried); `rebase` (`rebase.updateRefs` is carried and
    ///   moves other branches, measured on 2.47.3); `bisect` (`refs/bisect`); `pack-refs`, `gc`, `reflog`, `maintenance`
    ///   (they rewrite or remove every ref and reflog);
    /// - `worktree add` (a new branch and a new admin directory); `remote` but its forms that read or write only config
    ///   (none, `-v`, `show`, `get-url`, `set-url`, `set-branches`, `add` without `-f`);
    /// - round 6f (review RB, RB-13): `symbolic-ref` but its reading forms (`symbolicRefWrites`, ported from the package).
    var updatesOtherRefs: Bool {
        guard let verb else { return false }
        let always: Set<String> = [
            "push", "fetch", "pull", "branch", "tag", "update-ref", "stash", "notes", "replace", "checkout",
            "switch", "rebase", "bisect", "pack-refs", "gc", "reflog", "maintenance",
        ]
        if always.contains(where: { HostPathBytes.same($0, verb) }) { return true }
        if HostPathBytes.same(verb, "symbolic-ref") { return Self.symbolicRefWrites(operands) }
        let sub = operands.first { !HostPathBytes.startsWithDash($0) }
        switch verb {
        case "worktree":
            return sub == "add"
        case "remote":
            guard let sub else { return false }
            switch sub {
            case "show", "get-url", "set-url", "set-branches": return false
            // Round 6i (review Y, Y6h-1): `--fetch` as git abbreviates it (`--fe`, measured accepted) and `f` in a short
            // cluster (`-ft`) fetch too, so they walk the refs as `-f` does.
            case "add":
                return operands.contains {
                    HostGitHardening.spellsLongOption($0, "--fetch") || Self.singleDashClusterHolds($0, UInt8(ascii: "f"))
                }
            default: return true
            }
        default:
            return false
        }
    }

    /// Round 6f (review RB, RB-13; the package's `HostGitHardening.symbolicRefWrites`, h3-sdk-fix-6-r2): whether
    /// `symbolic-ref <rest>` writes. It reads exactly when it names one ref (one operand) and every option is one of the
    /// reading ones: `-q`/`--quiet`, `--short`/`--no-short`, `--recurse`/`--no-recurse`. Anything else (a second operand,
    /// the new target; `-d`/`--delete`; `-m <reason>`; an option not listed, an abbreviation included) is a write. By bytes.
    /// Round 6i (Y6h-1; the rule of `HostGitHardening.shortClusterHolds`, which is private there): `argument` is a single-dash
    /// cluster (`-x…`, not `--`) whose bytes after the `-` hold `letter` before any `=`. Over-inclusive where a byte is
    /// another option's attached value (more walks only).
    private static func singleDashClusterHolds(_ argument: String, _ letter: UInt8) -> Bool {
        let bytes = Array(argument.utf8)
        guard bytes.count >= 2, bytes[0] == 0x2D, bytes[1] != 0x2D else { return false }
        return bytes.dropFirst().prefix { $0 != 0x3D }.contains(letter)
    }

    static func symbolicRefWrites(_ rest: [String]) -> Bool {
        let reading = ["-q", "--quiet", "--short", "--no-short", "--recurse", "--no-recurse"]
        var operands = 0
        var optionsEnded = false
        for argument in rest {
            if !optionsEnded, HostPathBytes.same(argument, "--") || HostPathBytes.same(argument, "--end-of-options") {
                optionsEnded = true
                continue
            }
            if !optionsEnded, HostPathBytes.startsWithDash(argument), !HostPathBytes.same(argument, "-") {
                guard reading.contains(where: { HostPathBytes.same($0, argument) }) else { return true }
                continue
            }
            operands += 1
        }
        return operands != 1
    }

    /// Round 6f (review RB, RB-1 (b); H3-D130; the package's `HostGitHardening.updateRefNames`, h3-sdk-fix-6-r2,
    /// adapted): the ref an `update-ref` call names, for step 5b to check as it checks `HEAD`'s target
    /// (`ResolverNames.inspect(_:alsoTarget:alsoRefs:)`). `[]` for any other verb, for no operand and for `HEAD` (a
    /// `--no-deref` update writes `G/HEAD`, a regular file by step 5b; a dereferencing one writes the target `inspect`
    /// already checks). Nil (refused, `.linkBelowRoot`) for:
    /// - an operand that is not a well-formed `refs/…` name (`ResolverNames.refnameIsWellFormed`): a pseudo-ref git keeps
    ///   directly in `G` (`ORIG_HEAD`, `MERGE_AUTOSTASH`) included; the app names only `HEAD` and `refs/…`;
    /// - in a linked worktree, a per-worktree name (`refs/bisect/`, `refs/worktree/`, `refs/rewritten/`), which git writes
    ///   below `G` where this check does not look;
    /// - `--stdin` (the names would be in the input; the app never uses it) and any option this parser does not know.
    ///   git's options read here: `-m <reason>`, `-m<reason>`, `-d`, `--no-deref`, `--create-reflog`, `-z`, and `--` or
    ///   `--end-of-options` ending the options. Every comparison by bytes.
    func updateRefNames(linkedWorktree: Bool) -> [String]? {
        guard let verb, HostPathBytes.same(verb, "update-ref") else { return [] }
        let flags = ["-d", "--no-deref", "--create-reflog", "-z"]
        var name: String?
        var optionsEnded = false
        var index = 0
        while index < operands.count {
            let argument = operands[index]
            index += 1
            if !optionsEnded {
                if HostPathBytes.same(argument, "--") || HostPathBytes.same(argument, "--end-of-options") {
                    optionsEnded = true
                    continue
                }
                if HostPathBytes.same(argument, "-m") {
                    index += 1
                    continue
                }
                if HostPathBytes.startsWithDash(argument), !HostPathBytes.same(argument, "-") {
                    let bytes = Array(argument.utf8)
                    let attachedMessage = bytes.count > 2 && bytes[1] == UInt8(ascii: "m")
                    guard attachedMessage || flags.contains(where: { HostPathBytes.same($0, argument) }) else {
                        return nil
                    }
                    continue
                }
            }
            if name == nil { name = argument }
        }
        guard let name, !HostPathBytes.same(name, "HEAD") else { return [] }
        guard ResolverNames.isNamedRef(name) else { return nil }
        if linkedWorktree,
           ["refs/bisect/", "refs/worktree/", "refs/rewritten/"].contains(where: { name.utf8.starts(with: $0.utf8) })
        {
            return nil
        }
        return [name]
    }
}

/// Lexical path arithmetic: absolute, standardised, whole components, every cut and comparison by bytes (round 6d, item
/// 12, `HostPathBytes`): a `Character`-level cut merges a `/` with a combining mark after it or a prepended mark before
/// it (review 10, S2-2, S2-5, S3-1), and `==` takes the two Unicode normal forms as equal.
private enum ResolverPath {
    /// The lexical components of `path` (made absolute against the process's working directory first), cut at 0x2F;
    /// nil when a `..` would climb above `/` or the path holds a NUL (the old normaliser clamped at `/`: refused now).
    static func components(ofAbsolute path: String) -> [String]? {
        let absolute = path.utf8.first == HostPathBytes.slash
            ? path : FileManager.default.currentDirectoryPath + "/" + path
        return HostPathBytes.lexicalComponents(absolute)
    }

    static func path(_ components: [String]) -> String {
        "/" + components.joined(separator: "/")
    }

    /// `path` made absolute and standardised lexically by bytes: no `.`, `..` or empty components; nil as
    /// `components(ofAbsolute:)`.
    static func lexical(_ path: String) -> String? {
        components(ofAbsolute: path).map { Self.path($0) }
    }

    /// `relative` against `base` when it is not absolute, standardised; nil as `lexical`.
    static func lexicalJoin(_ base: String, _ relative: String) -> String? {
        if relative.utf8.first == HostPathBytes.slash { return lexical(relative) }
        if relative.isEmpty { return lexical(base) }
        return lexical(base + "/" + relative)
    }

    static func join(_ directory: String, _ name: String) -> String {
        sameBytes(directory, "/") ? "/" + name : directory + "/" + name
    }

    /// Nil for `/` (and for a path `lexical` refuses).
    static func parent(_ path: String) -> String? {
        guard let parts = components(ofAbsolute: path), !parts.isEmpty else { return nil }
        return Self.path(Array(parts.dropLast()))
    }

    /// The form a comparison against the agent-writable roots takes on both sides (S2 of review 2): a default APFS
    /// volume's fold (`HostPathBytes.apfsFoldKey`: canonical decomposition, then the full Unicode case fold, so `ſ` is `s`
    /// and `ß` is `ss`; not Swift's lower-casing, which folds less; round 6k), as a string so that it can be compared by
    /// bytes. It folds more than the trust snapshot's own fold did before round 6i (which missed `ſ`), so a comparison
    /// here can only answer "inside" more often, which refuses more.
    /// Round 6i (supervisor's item, H3-D177 / SP-F1): the containment key (`HostPathBytes.containmentKey`: the APFS fold,
    /// then a leading `/system/volumes/data/<firmlinked entry>` rewritten to `/<entry>`), as the trust snapshot's own fold
    /// is since 6i-W0. Its users: the remembered "found inside a root" set (`ResolverInside`, an equality against what
    /// was found inside the roots), the recorded-directory comparison (`isRecordedInTrust`), and single-name folds
    /// (`ResolverNames.Listing`, `ResolverSpelling`), for which the two folds give the same bytes (a name has no leading
    /// `/`). For every path not spelled through `/System/Volumes/Data` the bytes are the APFS fold's; for one that is, the
    /// key can only match more (stricter).
    static func folded(_ path: String) -> String {
        #if DEBUG
        HostGitTrustRootIndex.testFoldCounter?.add()   // round 6h (wiring-C): tests count these folds too, per task
        #endif
        return HostPathBytes.containmentKey(path).string ?? path
    }

    /// `folded`, as a byte key.
    static func foldKey(_ path: String) -> HostPathBytes.PathKey {
        HostPathBytes.containmentKey(path)
    }

    /// The same bytes (fix round 4, N9 of delta review 2; `HostPathBytes.same`): where a comparison means "the very path
    /// the kernel resolves", Swift's `==`, which takes the two Unicode normal forms as equal, is not enough. Nil equals
    /// only nil.
    static func sameBytes(_ left: String?, _ right: String?) -> Bool {
        HostPathBytes.same(left, right)
    }

    /// `C` when `admin` is lexically `<C>/worktrees/<name>` with `<name>` one component and `C` not `/`; else nil. Cut at
    /// bytes: an admin name that starts with a combining mark is one component, as the kernel reads it (S3-1).
    static func commonDirectory(ofAdmin admin: String) -> String? {
        guard let parts = components(ofAbsolute: admin), parts.count >= 3,
              sameBytes(parts[parts.count - 2], "worktrees")
        else { return nil }
        return Self.path(Array(parts.dropLast(2)))
    }

    /// The target of a `.git` pointer file's content as git reads it (`read_gitfile_gently`): the bytes after
    /// `gitdir: ` (compared by bytes), a relative path taken from `folder` (the folder holding the `.git` file), made
    /// lexical; nil when the content does not start with those bytes or the path is refused by `lexical`.
    static func pointerTarget(_ content: String, relativeTo folder: String) -> String? {
        let bytes = Array(content.utf8)
        let prefix = Array("gitdir: ".utf8)
        guard bytes.starts(with: prefix), bytes.count > prefix.count else { return nil }
        return lexicalJoin(folder, String(decoding: bytes[prefix.count...], as: UTF8.self))
    }
}

/// Step 3's link-free walk (H3-D32): the canonical path built component by component from `/`. While the prefix built so
/// far lies outside every agent-writable root a link is followed (at most 32 in all); once it equals or lies inside one,
/// every further component must be a real directory, by `lstat`.
private enum ResolverWalk {
    private static let maxLinks = 32

    /// Nil when a component below a root is a link or not a directory, or the links do not resolve. Every component is a
    /// byte component (round 6d, item 12; review 10 S2-5): a root whose last name ends in a prepended mark (U+0600,
    /// U+0D4E, ...) or a name below it that starts with a combining mark stays its own component, so a link directly below
    /// such a root is checked, never followed.
    static func linkFree(_ lexicalPath: String, index: HostGitTrustRootIndex) -> String? {
        var built: [String] = []
        guard let start = ResolverPath.components(ofAbsolute: lexicalPath) else { return nil }
        var pending = Array(start.reversed())
        var links = 0
        while let component = pending.popLast() {
            if ResolverPath.sameBytes(component, ".") || component.isEmpty { continue }
            if ResolverPath.sameBytes(component, "..") {
                if !built.isEmpty { built.removeLast() }
                continue
            }
            let prefix = ResolverPath.path(built)
            // Folded on both sides (S2 of review 2; round 6d: the APFS fold, which also takes `ſ` for `s`): a prefix
            // spelled like a root in another letter case or normal form counts as below it. This can only make the walk
            // stricter (a link there refuses instead of being followed), never looser.
            // Round 6h (wiring-C): from the snapshot's root index, the same answer as folding every root here (one fold of
            // `prefix`, then a lookup per component prefix, whatever the number of roots).
            let belowRoot = index.contains(prefix)
            switch ResolverFiles.entry(at: ResolverPath.path(built + [component])) {
            case .directory:
                built.append(component)
            case .link(let target):
                guard !belowRoot, let target, !target.isEmpty, !HostPathBytes.containsNUL(target) else { return nil }
                links += 1
                guard links <= maxLinks else { return nil }
                if target.utf8.first == HostPathBytes.slash { built.removeAll() }
                pending.append(contentsOf: HostPathBytes.components(target, omittingEmpty: true).reversed())
            case .regular, .other, .missing:
                // Outside every root a missing or non-directory component is kept as written: git then fails on it
                // itself, and nothing there is agent-writable.
                if belowRoot { return nil }
                built.append(component)
            }
        }
        return ResolverPath.path(built)
    }
}

/// Whether step 5b (`ResolverNames`) applies to a location (fix round 3, item 2): only inside an agent-writable root,
/// where an agent can plant a link at a name git writes; outside every root the resolver checks what it checked before
/// fix round 2.
///
/// `resolve` is given a snapshot and decides with it (`lies`). `identity(of:)` is not, and `HostGitLocation` records
/// nothing about roots, so it asks `applies(to:)`: the location's common directory was found inside a root by any earlier
/// `resolve` of this process (`remember`, called by `accept` before its check, whatever the outcome), or the location lies
/// inside a root of the process's current snapshot (`HostGitTrust.current`). The remembered set only grows, so the
/// answer can only turn from "outside" to "inside", never back: a location `resolve` saw inside a root is checked as such
/// by every identity taken after, even when the snapshot the caller read before `resolve` and the one current at the
/// identity differ (the runner reads its snapshot before several awaits; a publish can drop a removed project's roots).
/// The after-call check does not ask again: it follows the identity (`ResolverNames.appliedKey`).
private enum ResolverInside {
    /// Common directories found inside an agent-writable root by `resolve`, folded; never cleared (one entry per
    /// repository the process has located inside a root).
    private static let remembered = RememberedDirectories()

    /// Whether W (when there is one), the git directory or the common directory lies inside a root of `trust`.
    static func lies(_ location: HostGitLocation, trust: HostGitTrustSnapshot) -> Bool {
        trust.isInsideAgentWritableRoot(location.commonDirectory)
            || trust.isInsideAgentWritableRoot(location.gitDirectory)
            || location.workTree.map { trust.isInsideAgentWritableRoot($0) } == true
    }

    /// Keyed by the folded form (fix round 4, D7; the snapshot's fold): on a volume that ignores letter case an agent can
    /// rename `.git` to `.GIT`, and `resolve` then returns C in the new spelling; folded, it is still the remembered
    /// directory. On a volume that keeps case two folders that fold alike share a key, and both are checked as inside:
    /// stricter only.
    static func remember(_ location: HostGitLocation) {
        remembered.insert(ResolverPath.foldKey(location.commonDirectory))
    }

    static func applies(to location: HostGitLocation) -> Bool {
        remembered.contains(ResolverPath.foldKey(location.commonDirectory)) || lies(location, trust: HostGitTrust.current)
    }

    /// Keys are bytes of the folded form (round 6d: `PathKey`, never `String`, whose `Set` merges normal forms).
    private final class RememberedDirectories: @unchecked Sendable {
        private let lock = NSLock()
        private var directories = Set<HostPathBytes.PathKey>()

        func insert(_ directory: HostPathBytes.PathKey) {
            lock.lock()
            defer { lock.unlock() }
            directories.insert(directory)
        }

        func contains(_ directory: HostPathBytes.PathKey) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return directories.contains(directory)
        }
    }
}

/// `lstat`, `realpath` and the bounded pointer reads, with Foundation fallbacks on Windows (section 5.1, H3-D115).
private enum ResolverFiles {
    enum Entry: Equatable {
        case directory
        case regular
        /// A link; nil target when it could not be read.
        case link(String?)
        /// A FIFO, a socket, a device, or an entry `lstat` could not read for a reason other than its absence.
        case other
        case missing
    }

    enum Pointer: Equatable {
        /// The content without its trailing `\n` and `\r` bytes, as git reads it.
        case text(String)
        /// A link at the name, a directory, a FIFO or another special file.
        case notRegular
        /// Missing, over `pointerReadLimit`, not UTF-8, holding a NUL, or another read failure.
        case unreadable
    }

    /// Step 5a: each absent or a real directory.
    static let directoryChildren = ["objects", "refs", "logs", "worktrees", "rr-cache", "lfs", "reftable", "info"]
    /// Step 5a: each absent or a regular file; `HEAD` must exist.
    static let fileChildren = ["packed-refs", "shallow", "HEAD", "config"]
    /// The children whose identities join the location identity (section 3.5.4).
    static let comparedChildren = ["objects", "refs", "logs", "worktrees"]

    static func entry(at path: String) -> Entry {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return FileManager.default.fileExists(atPath: path) ? .other : .missing
        }
        switch attributes[.type] as? FileAttributeType {
        case .typeSymbolicLink?:
            return .link(try? FileManager.default.destinationOfSymbolicLink(atPath: path))
        case .typeDirectory?:
            return .directory
        case .typeRegular?:
            return .regular
        default:
            return .other
        }
        #else
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return .directory
        case S_IFREG:
            return .regular
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: 4097)
            let count = readlink(path, &buffer, 4096)
            guard count >= 0 else { return .link(nil) }
            let bytes = buffer[0..<count].map { UInt8(bitPattern: $0) }
            // A target that is not valid UTF-8 is a link whose target cannot be read here (round 6d: never a U+FFFD
            // substitute, which would walk a path the kernel does not): the walk refuses it.
            return .link(HostPathBytes.validUTF8(bytes))
        default:
            return .other
        }
        #endif
    }

    /// The entry's own identity (`lstat`: a link has one of its own); nil when it is missing.
    static func lstatIdentity(_ path: String) -> SessionFileOpen.Identity? {
        HostGitLocationIdentity.workTreeIdentity(path)
    }

    /// The entry's own identity from one `lstat`, only when that same `lstat` shows a real directory; nil when it is
    /// missing, a link or anything else. `identity(of:)` records with it, so a recorded identity is never a link's.
    static func lstatDirectory(_ path: String) -> SessionFileOpen.Identity? {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return nil }
        return SessionFileOpen.Identity(device: device, inode: inode)
        #else
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return SessionFileOpen.Identity(info)
        #endif
    }

    /// `realpath(3)`; nil when the path does not resolve.
    static func realPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        // Not valid UTF-8: nil (round 6d), so every comparison with it fails instead of matching a U+FFFD spelling.
        return HostPathBytes.validUTF8(UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map {
            UInt8(bitPattern: $0)
        })
        #endif
    }

    /// Step 7: `HEAD` a regular file, `objects` and `refs` directories, and no `commondir` (an admin directory is not bare).
    static func isBareRepository(_ directory: String) -> Bool {
        entry(at: ResolverPath.join(directory, "HEAD")) == .regular
            && entry(at: ResolverPath.join(directory, "objects")) == .directory
            && entry(at: ResolverPath.join(directory, "refs")) == .directory
            && entry(at: ResolverPath.join(directory, "commondir")) == .missing
    }

    /// A pointer file (`.git`, `commondir`, `gitdir`) read with `SessionFileOpen.readRegularFile(_:limit:)` at
    /// `pointerReadLimit` bytes: a link at the name, a FIFO and a directory are refused without blocking. The descriptor is
    /// opened and closed inside `readRegularFile` on every path.
    static func readPointer(_ path: String) -> Pointer {
        let data: Data
        do {
            data = try SessionFileOpen.readRegularFile(path, limit: HostGitLocationResolver.pointerReadLimit)
        } catch let failure as SessionFileOpen.Failure {
            return failure.isNotRegularFile ? .notRegular : .unreadable
        } catch {
            return .unreadable
        }
        var bytes = [UInt8](data)
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes.removeLast() }
        guard !bytes.contains(0), let text = HostPathBytes.validUTF8(bytes) else { return .unreadable }
        return .text(text)
    }
}

/// The spelling of a path (fix round 2 of part B, item 3). On a case-insensitive or normalization-insensitive volume (APFS
/// and HFS+ by default) a path can be given in another letter case, or the other Unicode normal form, than the names on
/// disk, with no link involved; `realpath(3)` on Darwin answers with the names on disk, so the `realpath(x) == x` checks of
/// `checkShape` would refuse an honest repository whose recorded path is spelled differently, and the repository key
/// (`HostGitProfile.repositoryKey`, a digest of the bytes of `C`) would differ between two spellings of one repository.
///
/// The rule (the trust snapshot uses the same call and the same fold for its roots, S2): `realpath(3)` of the path, adopted
/// only when (1) its bytes differ from the path's, (2) both have the same number of components and each pair is equal once
/// folded (`ResolverPath.folded`: the APFS fold, canonical decomposition then the full case fold), and (3) from the first
/// component whose bytes differ to the last, `lstat` of the given prefix and of the `realpath` prefix both show a real
/// directory (never a link) with the same device and inode. Else the path is kept as given, and the checks that follow
/// refuse it or accept it exactly as before.
///
/// Why that is enough for no link to be followed by this step: before the first differing component the two are the same
/// bytes, and `realpath` returns a component's own bytes only when it is not a link (a link that resolves to its own path is
/// a loop, and `realpath` fails); from there on, every prefix of the given path is itself a real directory (`lstat` does
/// not follow the last component, and every earlier one was shown to be no link the same way), and it is the very directory
/// the `realpath` prefix names. So the two spell one chain of real directories, differing only in how the volume compares
/// names. On a case-sensitive volume two such prefixes are two directories (no hard links to directories), condition (3)
/// fails, and the step changes nothing: a link `Repo` -> `repo` is refused by condition (3), not adopted. The step only
/// chooses which spelling the checks run on; it skips none of them.
private enum ResolverSpelling {
    static func respelled(_ path: String) -> String {
        #if os(Windows)
        return path
        #else
        guard let real = ResolverFiles.realPath(path), !real.utf8.elementsEqual(path.utf8),
              let given = ResolverPath.components(ofAbsolute: path), let disk = ResolverPath.components(ofAbsolute: real),
              given.count == disk.count
        else { return path }
        var differs = false
        for index in given.indices {
            if !differs, given[index].utf8.elementsEqual(disk[index].utf8) { continue }
            // Folded and compared as bytes (round 6d): the APFS fold, which also takes `ſ` for `s`. Condition (3) below
            // still requires the same directory, so a wider fold accepts nothing more.
            guard ResolverPath.foldKey(given[index]) == ResolverPath.foldKey(disk[index]) else { return path }
            differs = true
            guard let spelled = ResolverFiles.lstatDirectory(ResolverPath.path(Array(given[...index]))),
                  let onDisk = ResolverFiles.lstatDirectory(ResolverPath.path(Array(disk[...index]))),
                  spelled == onDisk
            else { return path }
        }
        return ResolverPath.path(disk)
        #endif
    }

    /// Whether `spelled` (a pointer's content, in the spelling git was given) names `location` (in the file system's
    /// spelling): the same string, or the same once respelled by the rule above.
    static func names(_ spelled: String, _ location: String) -> Bool {
        // Byte for byte (fix round 4, N9): the respelling already answers the bytes on disk.
        ResolverPath.sameBytes(spelled, location) || ResolverPath.sameBytes(respelled(spelled), location)
    }
}

/// Section 3.5.1 step 5b (fix round 2 of part B, items 1 and 2; the git-writes drill's option (i)): the names git writes by
/// name inside the real admin directories, with the git directory of the call `G` (`T`, or `C` for a main checkout).
/// git opens `COMMIT_EDITMSG`, `FETCH_HEAD`, `MERGE_*`, `SQUASH_MSG` and the reflogs by name with truncation or append, and
/// takes `index` and `packed-refs` through a lock file that follows a link at the final name; a link at a directory below
/// `<C>/refs`, `<C>/logs` or `<C>/objects` redirects a creation. These checks make such a link, planted before the check,
/// refuse, and one left in place after the call a change. They narrow the hole to the window of one call; they do not close
/// it (an app-owned shadow of the admin directory does).
///
/// Names are looked up the way the volume finds them (fix round 4, D1): every listing is keyed by the folded name (the
/// snapshot's fold, `ResolverPath.folded`), so on a volume that ignores letter case a `head`, `LOGS` or `OBJECTS` is checked
/// as the `HEAD`, `logs` or `objects` git opens; a directory in which two entries fold alike, or in which a name is not
/// ASCII, is refused (no honest git directory has either; the second closes any gap between the app's fold and the
/// volume's own case folding, which also takes `ſ` for `s`: the fold is a full case fold since round 6k, and the rule
/// stays for names outside ASCII); `<G>/HEAD` is read by its path whatever the listing says.
///
/// What one `inspect` costs, beyond the rest of the resolver: one directory read of `G`, one of `C` when it is not `G`, one
/// of `<C>/objects`, one of `<C>/objects/info` and one of `<C>/objects/pack` (at most five; `objects/pack` grows with the
/// number of packs, a few entries each); `lstat` of `<G>/logs/HEAD`, `<C>/refs/heads`, `<C>/logs/refs`,
/// `<C>/logs/refs/heads`, the branch `HEAD` names below `refs/heads` and `logs/refs/heads` (one per component), `refs/stash`
/// and `logs/refs/stash` (eight for a one-component branch, two more per further component); one bounded read of `<G>/HEAD`,
/// one of the branch's loose ref file when there is one (D2), and one of `objects/info/alternates`; an `fstatat` per entry
/// only where the file system gives no entry type. Apart from `objects/pack`, nothing grows with the number of refs or
/// objects. The walk of every ref (`ResolverRefs`) is apart, and only for the verbs that update other refs.
private enum ResolverNames {
    /// The entries read from one directory at most; more refuses. An honest `.git` holds about 20, an admin directory about
    /// 10, `objects` at most 258 (256 fan-out directories, `pack`, `info`), `objects/info` at most 6.
    static let maxEntries = 1024
    /// The entries of `<C>/objects/pack` at most (fix round 4, D6): three to seven files per pack (`.pack`, `.idx`, `.rev`,
    /// `.bitmap`, `.keep`, `.promisor`, `.mtimes`), so about 1,500 packs and more. An honest repository with automatic gc
    /// keeps fewer than 50 (`gc.autoPackLimit`); one above this bound is refused (`tooManyPacks`, round 6d) until its
    /// packs are repacked. The one constant the refusal's text quotes (`HostGitLocationRefusal.packFolderEntryLimit`).
    static let maxPackEntries = HostGitLocationRefusal.packFolderEntryLimit
    /// In `<C>/objects/info` (fix round 4, D6; gitrepository-layout(5) and the commit-graph documentation): each absent or
    /// a regular file. `commit-graphs` is absent or a real directory.
    /// Round 6g (doc only): `grafts` here is not git's graft file. git reads grafts from `<C>/info/grafts` (`core.graftFile`'s
    /// default; `GIT_GRAFT_FILE` is always unset by the hardening), not from `objects/info`; the name is checked here only
    /// because it is harmless to require. A profiled call never reads the repository's `info/grafts` at all: `S/info` is
    /// the profile's own folder, not a link into `C` (`HostGitReadRepository`'s profile links). Nothing else changes.
    static let objectInfoFiles = ["packs", "commit-graph", "alternates", "http-alternates", "grafts"]
    /// In `G`: each absent or a regular file (git opens them by name, or locks them, for writing). Round 6d (item 4,
    /// delta review 8 F1): `MERGE_AUTOSTASH` too, the autostash of a `merge --autostash` git applies at the merge's end.
    /// Round 6g (review RC, H3-D150): `config.worktree` too. git reads `<G>/config.worktree` at start-up whenever
    /// `extensions.worktreeConfig` is on, before any include rule applies and also in the calls that list only the user's
    /// own scopes (`HostGitReadRepository.userScopeListing` B, the user-programs probe), so a FIFO there would hold every
    /// call in the repository until its bound. Checked whether or not the extension is on (stricter).
    static let gitDirectoryFiles = [
        "index", "HEAD", "COMMIT_EDITMSG", "MERGE_MSG", "MERGE_MODE", "SQUASH_MSG", "MERGE_HEAD", "FETCH_HEAD", "ORIG_HEAD",
        "AUTO_MERGE", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "MERGE_AUTOSTASH", "config.worktree",
    ]
    /// Round 6d (item 4): the rebase state folders in `G` and the autostash file in each (`rebase-merge/autostash`,
    /// `rebase-apply/autostash`): each folder absent or a real directory (a link directly inside `G` is refused anyway),
    /// the file in it absent or a regular file. Only these names below the folders are looked at.
    static let rebaseStateFolders = ["rebase-merge", "rebase-apply"]
    /// Round 6h (audit AU-2): the entries the walk of one rebase state folder visits at most. git writes about 15 files in
    /// `rebase-merge` and one patch file per commit in `rebase-apply`, so this is a rebase of about 10,000 commits; over it
    /// is `linkBelowRoot` (stated).
    static let rebaseStateEntryLimit = 10_000

    /// Round 6h (review Y, Y6g-3 (a)): `path` is a regular file larger than `HostGitReadRepository.repositoryConfigLimit`,
    /// by `lstat` (no link followed; a link or another kind is the kind checks' business, absent is fine).
    static func exceedsConfigLimit(_ path: String) -> Bool {
        exceedsSize(path, limit: HostGitReadRepository.repositoryConfigLimit)
    }

    /// Round 6i (review Y, Y6h-6): the most a loose ref (`refs/…`) may hold, and a reflog (`logs/refs/…`), before the
    /// location is refused as `unreadableState` (M37). An honest loose ref is one line (an object id or `ref: …`).
    static let looseRefLimit = 4096
    static let reflogLimit = 64 << 20
    /// Round 6j (review Y, Y6i-1; H3-D190; the owner's decision of 2026-11-25): the most `<G>/logs/HEAD` may hold. git reads
    /// it backwards for a detached HEAD, and a file with no line break costs quadratic time (measured: 16 MiB about 3.3 s,
    /// 64 MiB about 48 s). An honest HEAD reflog of 16 MiB is about 100,000 entries, beyond what gc keeps for a human pace.
    static let headReflogLimit = 16 << 20
    /// Round 6j (Y6i-1; H3-D190): the pseudo-refs in `G` git reads whole (`refs_ref_exists` of the files backend reads the
    /// file to its end before it parses it; measured on Apple git 2.54: a sparse 2 GiB `CHERRY_PICK_HEAD` cost 2.8-4.4 GB of
    /// memory), each held to `looseRefLimit`. (Round 6k, RJ1-8; H3-D219: `MERGE_HEAD` is no longer in this list: git reads
    /// only its first line, measured, and a SHA-256 octopus of 64 parents or more is longer than 4096 bytes.)
    static let pseudoRefsAtLooseRefLimit = [
        "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "ORIG_HEAD", "AUTO_MERGE",
    ]
    /// Round 6k (RJ1-8; H3-D219): the pseudo-refs in `G` held to `reflogLimit` (64 MiB): `FETCH_HEAD` holds one line per
    /// fetched ref, and `MERGE_HEAD` one per parent of a merge (git reads its first line only; a SHA-256 octopus of 64
    /// parents or more is longer than 4096 bytes, so it must not be refused at `looseRefLimit`).
    static let pseudoRefsAtReflogLimit = ["FETCH_HEAD", "MERGE_HEAD"]
    /// Round 6k (RJ1-1; H3-D219; measured, facts2 B: git reads these state files of `G` whole or line by line, and a
    /// sparse 2 GiB one cost gigabytes of memory or its time limit): each, when present, a regular file (another kind is
    /// `linkBelowRoot`: a FIFO held the call until its time limit) of at most its bound, else `unreadableState` (M37').
    /// - `sequencer/todo`, `rebase-merge/git-rebase-todo`, `rebase-merge/done`: one line per commit of a cherry-pick,
    ///   revert or rebase (`pick <oid> <subject>`, 100-300 bytes), so 64 MiB (`reflogLimit`) is 200,000 commits or more,
    ///   beyond the 10,000 entries `rebaseStateEntryLimit` already allows a rebase's folder;
    /// - `BISECT_START`, `rebase-merge/{head-name,onto}`, `rebase-apply/{head-name,onto}`: one line, a ref name or an
    ///   object id, so `looseRefLimit` (4096).
    /// Round 6l (RK2-3; measured on Apple git 2.54: `rebase --abort` read `rebase-merge/orig-head` and `autostash` whole,
    /// `rebase --quit` read `autostash` whole, 2 GiB of memory for a sparse 2 GiB file; `strategy` was read by neither):
    /// - `rebase-merge/{orig-head,head,autostash}` and `rebase-apply/{orig-head,autostash}`: one object id each, so
    ///   `looseRefLimit` (4096). NO blanket limit on the rebase folders: `rebase-apply/` holds the patch files of the
    ///   commits being applied, which are honestly large; only the names listed here are bounded (the folder walk below
    ///   checks the kinds of the rest);
    /// - `rebase-merge/update-refs` (round 6l, RK2-2: git reads it whole for `branch -D` and a fetch into `refs/heads/`,
    ///   in every worktree, the call's own included): one line per branch the rebase updates, so 1 MiB.
    static let boundedGitStateFiles: [(path: [String], limit: Int)] = [
        (["sequencer", "todo"], reflogLimit),
        (["rebase-merge", "git-rebase-todo"], reflogLimit),
        (["rebase-merge", "done"], reflogLimit),
        (["BISECT_START"], looseRefLimit),
        (["rebase-merge", "head-name"], looseRefLimit),
        (["rebase-merge", "onto"], looseRefLimit),
        (["rebase-apply", "head-name"], looseRefLimit),
        (["rebase-apply", "onto"], looseRefLimit),
        (["rebase-merge", "orig-head"], looseRefLimit),
        (["rebase-merge", "head"], looseRefLimit),
        (["rebase-merge", "autostash"], looseRefLimit),
        (["rebase-apply", "orig-head"], looseRefLimit),
        (["rebase-apply", "autostash"], looseRefLimit),
        (["rebase-merge", "update-refs"], HostGitReadRepository.repositoryConfigLimit),
    ]
    /// Round 6l (RK2-2; measured: `git branch -D <branch>` and `git fetch <remote> <src>:refs/heads/<dst>` read the rebase
    /// state of EVERY worktree whole, 2 GiB for a sparse 2 GiB file, and a FIFO held them until killed; `checkout -b`,
    /// `worktree add`, `status` and a plain `fetch origin` did not): the files git reads of another worktree's
    /// `rebase-merge/` and `rebase-apply/` folders, each with its bound, checked inside every `<C>/worktrees/<id>` and,
    /// from a linked worktree, inside the main worktree's git directory (`<C>` itself). `BISECT_START` of another worktree
    /// was read by none of the calls measured and is not listed.
    static let otherWorktreeRebaseFiles: [(folder: String, name: String, limit: Int)] = [
        ("rebase-merge", "head-name", looseRefLimit),
        ("rebase-merge", "onto", looseRefLimit),
        ("rebase-merge", "update-refs", HostGitReadRepository.repositoryConfigLimit),
        ("rebase-apply", "head-name", looseRefLimit),
        ("rebase-apply", "onto", looseRefLimit),
    ]
    /// Round 6k (RJ1-1; H3-D219): the same rule for files of `C`: `info/grafts` (git reads the whole file, and a line-less
    /// file costs quadratic time; grafts are deprecated, a few lines when honest) at 1 MiB, the bound of the repository's
    /// config (`HostGitReadRepository.repositoryConfigLimit`).
    static let boundedCommonStateFiles: [(path: [String], limit: Int)] = [
        (["info", "grafts"], HostGitReadRepository.repositoryConfigLimit),
    ]
    /// Round 6k (RJ1-1; H3-D219): the files of each `<C>/worktrees/<id>` that git reads for the verbs that list other
    /// worktrees (`ResolverCall.updatesOtherRefs`, `readsEveryAdminDirectory`): `HEAD` and `gitdir` are one line
    /// (`looseRefLimit`), `locked` holds a free-text reason (1 MiB, as `info/grafts`).
    static let adminStateFileLimits: [(name: String, limit: Int)] = [
        ("HEAD", looseRefLimit), ("gitdir", looseRefLimit), ("locked", HostGitReadRepository.repositoryConfigLimit),
    ]

    /// Round 6k (RJ1-1; H3-D219): `path` as a bounded state file: nil when it is absent or a regular file of at most
    /// `limit` bytes, `unreadableState` when it is a regular file over `limit`, `linkBelowRoot` for any other kind (a FIFO
    /// or a device would hold a read until the call's time limit; a link is followed by git). By `lstat`, nothing opened.
    static func stateFileRefusal(_ path: String, limit: Int) -> HostGitLocationRefusal? {
        switch ResolverFiles.entry(at: path) {
        case .missing: return nil
        case .regular: return exceedsSize(path, limit: limit) ? .unreadableState : nil
        default: return .linkBelowRoot
        }
    }

    /// Round 6j (review Y, Y6i-3; H3-D191; measured: git silently ignores dot-named files under `refs/heads`): whether git
    /// never reads an entry of this name as a ref, so the refs walk's SIZE limit skips it (its kind check stays). git's
    /// loose-ref iteration skips a name that starts with `.` or ends with `.lock`, and no ref name has such a component.
    /// By bytes: the first byte is `0x2E`, or the last five are `.lock`. A Finder `.DS_Store` (6,148 bytes) is one.
    static func gitIgnoresRefEntryName(_ name: [UInt8]) -> Bool {
        if name.first == 0x2E { return true }
        let lock: [UInt8] = [0x2E, 0x6C, 0x6F, 0x63, 0x6B]
        return name.count >= lock.count && Array(name.suffix(lock.count)) == lock
    }

    /// Round 6i: `exceedsConfigLimit`'s rule with any `limit`: `path` is a regular file larger than `limit` bytes, by
    /// `lstat` (no link followed; a link or another kind is the kind checks' business, absent is fine).
    static func exceedsSize(_ path: String, limit: Int) -> Bool {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value
        else { return false }
        return size > Int64(limit)
        #else
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return Int64(info.st_size) > Int64(limit)
        #endif
    }
    /// In `C`: each absent or a regular file.
    static let commonDirectoryFiles = ["packed-refs", "shallow", "gc.log"]
    /// The identity's key that records the ref `HEAD` named at the check (`HEAD:refs/heads/<branch>`). A ref name holds no
    /// `:`, so it never equals a path key.
    static let targetKeyPrefix = "HEAD:"
    /// Round 6f (RB-1 (b)): the identity's key prefix of a ref an `update-ref` call names (`update-ref:refs/heads/x`). It
    /// holds a `:`, so it never equals a path key, and it never starts with `targetKeyPrefix`.
    static let namedRefKeyPrefix = "update-ref:"

    /// Round 6f (RB-1 (b)): a name an `update-ref` may write inside a root: `refs/` and more, well formed
    /// (`refnameIsWellFormed`), valid UTF-8. By bytes.
    static func isNamedRef(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        let prefix = Array("refs/".utf8)
        return bytes.count > prefix.count && bytes.starts(with: prefix) && refnameIsWellFormed(bytes[...])
            && HostPathBytes.validUTF8(bytes) != nil
    }

    /// The identity's key of the alternates file, present only when the file was (its own `lstat` identity).
    static let alternatesKey = "objects/info/alternates"
    /// The value of a key recorded by kind only: "a real directory at the check" (or, for the target key, nothing at all).
    static let kindOnly = SessionFileOpen.Identity(device: 0, inode: 0)
    /// The identity's key that says step 5b was applied at the check (fix round 3: only inside an agent-writable root),
    /// so the after-call check applies it too. It holds a `:`, so it never equals a path key.
    static let appliedKey = "5b:applied"
    /// The entries below `<C>/worktrees` the walk of `adminDirectoriesHoldNoLink` visits at most (round 6e). An admin
    /// directory holds about 10 to 30 entries, so this is more than 1,500 linked worktrees.
    static let worktreeEntryLimit = 50_000
    /// The identity's key that says the walk of `<C>/worktrees` was made at the check (round 6e). It holds a `:`, so it
    /// never equals a path key.
    static let adminsWalkedKey = "5b:worktrees-walked"

    /// Round 6e (item 1's audit of the calls made without a profile): no link, FIFO or device at any depth below
    /// `<C>/worktrees` (real directories and regular files only), for the `worktree` verbs
    /// (`ResolverCall.readsEveryAdminDirectory`), inside an agent-writable root. Those verbs read every linked worktree's
    /// admin directory, not only the call's own `T`: `worktree list` (run WITHOUT a profile) prints each one's `HEAD` and
    /// `gitdir`; `worktree add` reads each `HEAD` to tell whether the branch is checked out elsewhere; `worktree remove`
    /// and `move` list them all; `worktree prune` (refused in the profile) deletes an admin directory with
    /// `remove_dir_recursively`, which opens a link to a folder and empties the folder it names. Measured on 2.47.3: a link
    /// `worktrees/x/HEAD` -> another repository's `refs/heads/main` made `worktree list` print that repository's commit;
    /// a link `worktrees/evil` -> a folder outside made `worktree prune` delete that folder's contents (with or without a
    /// `gitdir` file in it: "gitdir file does not exist" prunes too, whatever the expiry). git writes no link there.
    /// The descriptor walk of `ResolverRefs`, bounded by `worktreeEntryLimit` entries and 32 levels (over the bound is
    /// `linkBelowRoot` too: no honest repository comes near it). `resolve` walks for those verbs; the identity taken for
    /// the same call walks again and records `adminsWalkedKey`; the after-call check walks again exactly when it is there.
    /// Other verbs read other worktrees' `HEAD` too (`checkout`/`switch`/`branch -d` to tell where a branch is checked
    /// out, gc's reachability, pinned off): they read an object id through such a link, never print it, and are listed
    /// in round 6e's report.
    static func adminDirectoriesHoldNoLink(_ location: HostGitLocation) -> Bool {
        ResolverRefs.treeHoldsNoLink(location.commonDirectory, ["worktrees"], limit: worktreeEntryLimit)
    }

    /// Round 6k (RJ1-1; H3-D219): the size of the state files in each `<C>/worktrees/<id>` (`adminStateFileLimits`), for
    /// the verbs that read OTHER worktrees' admin files (`updatesOtherRefs`, `readsEveryAdminDirectory`, inside a root):
    /// `HEAD` and `gitdir` at 4096 bytes, `locked` at 1 MiB. Each entry of `worktrees` is a real directory (or a regular
    /// file, which git cannot read anything below and ignores, as `adminDirectoriesHoldNoLink` allows; a link, a FIFO or
    /// a device is `linkBelowRoot`), there are at most `worktreeEntryLimit` entries (more is `linkBelowRoot` too), and in
    /// each directory every named file is absent or regular and within its bound (over it `unreadableState`, another kind
    /// `linkBelowRoot`). Nil when `worktrees` is absent or everything holds; the sizes are not part of the identity or the
    /// after-call comparison (no `limitingSizes` walk). Names are never decoded: each entry is opened and looked at
    /// relative to the descriptor of `worktrees` with the bytes `readdir` gave (a name that is not valid UTF-8 is looked at
    /// like any other), no link followed. Windows: nil (no descriptors; the host-git route is not offered there).
    ///
    /// Round 6l (RK2-2; measured, see `otherWorktreeRebaseFiles`): also inside each admin directory, the rebase files
    /// git reads of another worktree (`rebase-merge/{head-name,onto,update-refs}`, `rebase-apply/{head-name,onto}`: 4096
    /// bytes, `update-refs` 1 MiB), and, when the call comes from a linked worktree, the same five names under the MAIN
    /// worktree's git directory (`<C>` itself holds the main worktree's `rebase-merge/` and `rebase-apply/`). The rule
    /// per file is `stateFileRefusal`'s, by `fstatat` relative to descriptors opened without following a link, nothing
    /// ever opened for reading: absent is fine, a regular file within its bound is fine, over it `unreadableState`, any
    /// other kind (a FIFO, a link, a device) `linkBelowRoot`; `rebase-merge` or `rebase-apply` itself must be a real
    /// directory or absent. Every verb that reaches this function (`updatesOtherRefs`, `readsEveryAdminDirectory`, so
    /// every form of `branch` and of `fetch`, `checkout`, `switch`, `rebase`, `pull`, `push`, `worktree`, ...) runs it;
    /// `status` and the other verbs outside those two lists do not.
    static func adminStateFilesRefusal(_ location: HostGitLocation) -> HostGitLocationRefusal? {
        #if os(Windows)
        return nil
        #else
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        func openDirectory(_ directory: Int32?, _ path: UnsafePointer<CChar>) -> Int32 {
            var descriptor: Int32
            repeat {
                if let directory { descriptor = openat(directory, path, flags) } else { descriptor = open(path, flags) }
            } while descriptor < 0 && errno == EINTR
            return descriptor
        }
        /// The rebase files of `otherWorktreeRebaseFiles` below the git directory open as `directory`.
        func rebaseFilesRefusal(in directory: Int32) -> HostGitLocationRefusal? {
            for folder in rebaseStateFolders {
                var kind = stat()
                guard fstatat(directory, folder, &kind, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }
                    return .linkBelowRoot
                }
                guard kind.st_mode & S_IFMT == S_IFDIR else { return .linkBelowRoot }
                let inside = openDirectory(directory, folder)
                guard inside >= 0 else {
                    if errno == ENOENT { continue }
                    return .linkBelowRoot           // replaced by a link (ELOOP) or a file (ENOTDIR) meanwhile
                }
                defer { _ = close(inside) }
                for file in otherWorktreeRebaseFiles where file.folder == folder {
                    var found = stat()
                    guard fstatat(inside, file.name, &found, AT_SYMLINK_NOFOLLOW) == 0 else {
                        if errno == ENOENT || errno == ENOTDIR { continue }
                        return .linkBelowRoot
                    }
                    guard found.st_mode & S_IFMT == S_IFREG else { return .linkBelowRoot }
                    if Int64(found.st_size) > Int64(file.limit) { return .unreadableState }
                }
            }
            return nil
        }
        // The main worktree's rebase state, seen from a linked worktree.
        if location.isLinkedWorktree, !ResolverPath.sameBytes(location.gitDirectory, location.commonDirectory) {
            guard let mainDirectory = HostPathBytes.withKernelPath(location.commonDirectory, { openDirectory(nil, $0) }),
                  mainDirectory >= 0
            else { return .linkBelowRoot }
            defer { _ = close(mainDirectory) }
            if let refusal = rebaseFilesRefusal(in: mainDirectory) { return refusal }
        }
        let worktrees = ResolverPath.join(location.commonDirectory, "worktrees")
        switch ResolverFiles.entry(at: worktrees) {
        case .missing: return nil
        case .directory: break
        default: return .linkBelowRoot
        }
        guard let top = HostPathBytes.withKernelPath(worktrees, { openDirectory(nil, $0) }), top >= 0 else {
            return .linkBelowRoot
        }
        defer { _ = close(top) }
        // The names, read through a duplicate of the descriptor (`closedir` closes the duplicate, not `top`).
        let listed = dup(top)
        guard listed >= 0, let stream = fdopendir(listed) else {
            if listed >= 0 { _ = close(listed) }
            return .linkBelowRoot
        }
        var names: [[CChar]] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                let failed = errno != 0
                _ = closedir(stream)
                if failed { return .linkBelowRoot }
                break
            }
            let name: [CChar] = withUnsafePointer(to: &item.pointee.d_name) { tuple in
                let raw = UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                return Array(UnsafeBufferPointer(start: raw, count: strlen(raw) + 1))
            }
            if name == [0x2E, 0] || name == [0x2E, 0x2E, 0] { continue }
            guard names.count < worktreeEntryLimit else {
                _ = closedir(stream)
                return .linkBelowRoot
            }
            names.append(name)
        }
        for name in names {
            var info = stat()
            guard fstatat(top, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }     // removed meanwhile
                return .linkBelowRoot
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR: break
            case S_IFREG: continue                  // git reads nothing below a file
            default: return .linkBelowRoot
            }
            let admin = openDirectory(top, name)
            guard admin >= 0 else {
                if errno == ENOENT { continue }
                return .linkBelowRoot               // replaced by a link (ELOOP) or a file (ENOTDIR) meanwhile
            }
            defer { _ = close(admin) }
            for file in adminStateFileLimits {
                var found = stat()
                guard fstatat(admin, file.name, &found, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT || errno == ENOTDIR { continue }
                    return .linkBelowRoot
                }
                guard found.st_mode & S_IFMT == S_IFREG else { return .linkBelowRoot }
                if Int64(found.st_size) > Int64(file.limit) { return .unreadableState }
            }
            // Round 6l (RK2-2): the other worktree's rebase files.
            if let refusal = rebaseFilesRefusal(in: admin) { return refusal }
        }
        return nil
        #endif
    }
    /// The one name directly inside G or C that may be a link (fix round 3, item 2b): a `hooks` folder shared by a link
    /// is an honest layout, and git neither reads it in the app's calls (`core.hooksPath` is pinned to an empty place)
    /// nor writes it in any verb the app issues through a location.
    static let linkAllowed: Set<String> = ["hooks"]

    /// One directory's entries by folded name (fix round 4, D1), and whether any is a link (counted apart from the names,
    /// which are decoded).
    struct Listing {
        var kinds: [String: ResolverFiles.Entry] = [:]
        var hasLink = false

        /// The kind of the entry the volume would find for `name`, whatever letter case it is stored in.
        func kind(_ name: String) -> ResolverFiles.Entry? {
            kinds[ResolverPath.folded(name)]
        }
    }

    enum HeadTarget: Equatable {
        /// Detached (an object id), or content git itself would not take as a ref: no ref to check.
        case noRef
        /// A local branch, `refs/heads/<…>`, as components.
        case ref([String])
        /// `ref:` followed by anything but a well-formed local branch name: another namespace (`refs/worktree/…`,
        /// `refs/bisect/…`, `refs/remotes/…`, `refs/tags/…`, D3), or a name `check_refname_format` refuses (D4).
        case invalid
    }

    enum Alternates {
        case absent
        /// Present, holding no entry; its own `lstat` identity.
        case noEntry(SessionFileOpen.Identity)
        /// A regular file that names at least one other object store (round 6d: `sharedObjectStore`, M23).
        case entries
        /// A link, a FIFO, a file over the bound, or a read failure (`linkBelowRoot`).
        case refused
    }

    /// What one directory read gave (round 6d: the entry bound has its own outcome, so `objects/pack` over
    /// `maxPackEntries` is `tooManyPacks`, not `linkBelowRoot`).
    enum ListingResult {
        case listed(Listing)
        /// More than the bound's entries.
        case tooMany
        /// Not opened or not read (a link at the folder, not a folder), two entries that fold alike, or a name that is
        /// not ASCII or not valid UTF-8.
        case refused
    }

    /// Checks the names and returns what the identity records of them (keys relative to C): the fixed directories present
    /// as real directories (`kindOnly`), the ref `HEAD` names, and the alternates file's identity when it is present.
    /// `alsoTarget` (the after-call check) is a ref recorded at the check whose paths are checked as well.
    /// Round 6f (RB-1 (b)): `alsoRefs`, the refs an `update-ref` call names (`ResolverCall.updateRefNames`), each checked
    /// as `HEAD`'s target is (the chain of `<C>/<ref>` and `<C>/logs/<ref>`; a loose file holding `ref:` or that cannot be
    /// read is `linkBelowRoot`, not `symbolicBranch`, which speaks of the checked-out branch) and recorded under
    /// `namedRefKeyPrefix`, so the after-call check (`changed`) looks at them again. A name that is not a well-formed
    /// `refs/…` name is `linkBelowRoot`.
    static func inspect(
        _ location: HostGitLocation, alsoTarget: String?, alsoRefs: [String] = [], limitingSizes: Bool = true
    ) -> Result<[String: SessionFileOpen.Identity], HostGitLocationRefusal> {
        let git = location.gitDirectory
        let common = location.commonDirectory
        // (a) No entry directly inside G or C is a link, but `hooks` (`linkAllowed`): one directory read of each. Each
        // listing is keyed by folded name and refuses two entries that fold alike or a name that is not ASCII (D1).
        guard let gitEntries = listing(git, allowingLinks: linkAllowed), !gitEntries.hasLink else {
            return .failure(.linkBelowRoot)
        }
        let commonEntries: Listing
        if ResolverPath.sameBytes(git, common) {
            commonEntries = gitEntries
        } else {
            guard let entries = listing(common, allowingLinks: linkAllowed), !entries.hasLink else {
                return .failure(.linkBelowRoot)
            }
            commonEntries = entries
        }
        // Round 6d (item 1, delta review 6 R6-1): a reftable repository is refused inside an agent-writable root. git
        // takes every line of `reftable/tables.list` as a path below `reftable` and deletes and locks through it (an
        // agent's `../../<other repository>/.git/reftable/<table>.ref` made a ref update delete another repository's
        // table). Asked of `HEAD` first, by its path whatever the listing calls it: the stub git writes there in every
        // reftable repository, in `G` (C or a linked worktree's T) and in `C`.
        // Round 6e (review A2, A2-1): ANY entry named `reftable` (in the listing's fold, so `REFTABLE` too) directly in G
        // or C is refused as well, whatever `HEAD` holds and whether or not `<C>/config` declares the format. The
        // profile builder's refusal of a declared `extensions.refStorage` does not cover the calls that run without a
        // profile (`worktree list`, `rev-parse`, `config` and `remote` reads): measured on 2.47.3, a repository with
        // `extensions.refStorage=reftable` in `<C>/config`, a normal `HEAD` and the line
        // `../../../victim/.git/reftable/<table>.ref` in `reftable/tables.list` made a plain `git worktree list
        // --porcelain` print the OTHER repository's `HEAD`. Refused here, no call of any kind reaches git for it. (The
        // SDK's twin has refused any `reftable` entry since round 6d.) What remains for the builder: a repository that
        // declares the format and holds no `reftable` entry at all; git then reads and writes nothing there (2.47.3:
        // `status` "No commits yet", a commit fails with "reftable: transaction prepare: I/O error"), and the builder
        // refuses it, with M15's text (`HostGitRefusal.unknownExtensionText` for `refstorage`).
        if gitEntries.kind("reftable") != nil || commonEntries.kind("reftable") != nil {
            return .failure(.reftable)
        }
        for directory in [git, common] {
            if case .text(let head) = ResolverFiles.readPointer(ResolverPath.join(directory, "HEAD")),
               ResolverPath.sameBytes(head, reftableHeadStub)
            {
                return .failure(.reftable)
            }
        }
        // (b) The files git writes by name: absent or regular files, never a directory, a FIFO or a device.
        for name in gitDirectoryFiles where !absentOr(gitEntries.kind(name), .regular) { return .failure(.linkBelowRoot) }
        for name in commonDirectoryFiles where !absentOr(commonEntries.kind(name), .regular) {
            return .failure(.linkBelowRoot)
        }
        // Round 6j (review Y, Y6i-1; H3-D190; measured: git reads these whole): a pseudo-ref in `G` over its bound, by
        // `lstat` (no link followed), is a state Nucleic cannot read (`unreadableState`, M37). Not in the after-call
        // comparison (`limitingSizes: false`).
        if limitingSizes {
            for name in ResolverNames.pseudoRefsAtLooseRefLimit
            where gitEntries.kind(name) == .regular
                && exceedsSize(ResolverPath.join(git, name), limit: looseRefLimit)
            {
                return .failure(.unreadableState)
            }
            for name in ResolverNames.pseudoRefsAtReflogLimit
            where gitEntries.kind(name) == .regular
                && exceedsSize(ResolverPath.join(git, name), limit: reflogLimit)
            {
                return .failure(.unreadableState)
            }
            // Round 6k (RJ1-1; H3-D219): the other state files of `G` git reads whole, each regular or absent and
            // within its bound (`boundedGitStateFiles`); the same for `info/grafts` in `C`; and `<C>/HEAD` seen from a
            // linked worktree (git reads it to list the worktrees; `<G>/HEAD` of the call's own checkout is read by the
            // bounded pointer read below). Any other kind is `linkBelowRoot`, never a read that could hold the call.
            for file in boundedGitStateFiles {
                let full = file.path.reduce(git) { ResolverPath.join($0, $1) }
                if let refusal = stateFileRefusal(full, limit: file.limit) { return .failure(refusal) }
            }
            for file in boundedCommonStateFiles {
                let full = file.path.reduce(common) { ResolverPath.join($0, $1) }
                if let refusal = stateFileRefusal(full, limit: file.limit) { return .failure(refusal) }
            }
            if location.isLinkedWorktree, !ResolverPath.sameBytes(git, common),
               let refusal = stateFileRefusal(ResolverPath.join(common, "HEAD"), limit: looseRefLimit)
            {
                return .failure(refusal)
            }
        }
        // Round 6h (review Y, Y6g-3 (a); H3-D169): `<C>/config` and `<G>/config.worktree` no larger than the builder's
        // own bound (`HostGitReadRepository.repositoryConfigLimit`, 1 MiB), by `lstat`. git reads both at start-up in
        // every call made in the repository, the user listing B and the programs probe C included (both run through
        // this check), and before the builder's bounded read could refuse them; a sparse file of many GB held B under
        // the repository's lock until the probe's bound, and C's output could grow without limit. Refused as
        // `unreadableState` (M37 says the file may be too large). The builder refuses such a file anyway, so honest
        // use loses nothing. A file that grows after this check is bounded by the call's own time limit only (stated).
        for path in [ResolverPath.join(common, "config"), ResolverPath.join(git, "config.worktree")]
        where exceedsConfigLimit(path) {
            return .failure(.unreadableState)
        }
        // Round 6d (item 4): the rebase state folders absent or real directories, the autostash file in each absent or a
        // regular file (an agent-planted link there would be followed when git writes or reads the set-aside changes).
        // Round 6h (audit AU-2; H3-D172): every entry below a present folder, at every depth, a real directory or a
        // regular file (the descriptor walk of `ResolverRefs`, no link followed, at most `rebaseStateEntryLimit`
        // entries and 32 levels). The app's `rebase --abort` and `rebase --quit` read the state files (`head-name`,
        // `orig-head`, `onto`, …): a FIFO there held the call until its time limit, and a link there made git read
        // another file as rebase state. `sequencer/` is not walked: the app never runs `cherry-pick` or `revert`, and a
        // link at its top is refused by (a). Round 6k (RJ1-1; H3-D219): its `todo` is bounded above, with the other state
        // files git reads whole (`boundedGitStateFiles`).
        for folder in rebaseStateFolders {
            guard let kind = gitEntries.kind(folder) else { continue }
            guard kind == .directory else { return .failure(.linkBelowRoot) }
            let autostash = ResolverFiles.entry(at: ResolverPath.join(ResolverPath.join(git, folder), "autostash"))
            guard autostash == .regular || autostash == .missing else { return .failure(.linkBelowRoot) }
            guard ResolverRefs.treeOutcome(git, [folder], limit: rebaseStateEntryLimit) == .holds else {
                return .failure(.linkBelowRoot)
            }
        }
        var keys: [String: SessionFileOpen.Identity] = [:]

        // (c) `<G>/logs` and `<C>/logs` real directories or absent, `<G>/logs/HEAD` a regular file or absent.
        guard absentOr(gitEntries.kind("logs"), .directory), absentOr(commonEntries.kind("logs"), .directory) else {
            return .failure(.linkBelowRoot)
        }
        if gitEntries.kind("logs") == .directory {
            let logHead = ResolverFiles.entry(at: ResolverPath.join(ResolverPath.join(git, "logs"), "HEAD"))
            guard logHead == .regular || logHead == .missing else { return .failure(.linkBelowRoot) }
            // Round 6j (Y6i-1; H3-D190): git reads it backwards for a detached HEAD, one line at a time, so a huge file with
            // no line break costs quadratic time; bounded at `headReflogLimit` (not in the after-call comparison).
            if limitingSizes, logHead == .regular,
               exceedsSize(ResolverPath.join(ResolverPath.join(git, "logs"), "HEAD"), limit: headReflogLimit)
            {
                return .failure(.unreadableState)
            }
            if location.isLinkedWorktree, let admin = adminKey(location) { keys[admin + "/logs"] = kindOnly }
        }

        // The ref `HEAD` names, read by its path through the bounded no-follow read whatever the listing calls it (D1):
        // git opens `HEAD` by name, and the volume may find it stored as `head`. Missing or unreadable refuses (git finds
        // no repository without it either).
        var targets: [[String]] = []
        guard case .text(let head) = ResolverFiles.readPointer(ResolverPath.join(git, "HEAD")) else {
            return .failure(.linkBelowRoot)
        }
        // Round 6d (item 1): fix round 6c's acceptance of the reftable shape (E20) is gone; its stub `HEAD` was refused
        // above, so `HEAD` here is a files repository's.
        switch headTarget(head) {
        case .noRef: break
        case .invalid: return .failure(.linkBelowRoot)
        case .ref(let parts):
            targets.append(parts)
            keys[targetKeyPrefix + parts.joined(separator: "/")] = kindOnly
        }
        // Compared by bytes (round 6d): `[String] ==` takes the two normal forms of a branch name as one ref.
        if let alsoTarget, case .ref(let parts) = headTarget("ref: " + alsoTarget),
           !targets.contains(where: { HostPathBytes.same($0.joined(separator: "/"), parts.joined(separator: "/")) })
        {
            targets.append(parts)
        }
        // Round 6f (RB-1 (b)): the refs an `update-ref` names, apart from `targets` so that the `symbolicBranch` check
        // below stays the checked-out branch's own.
        var namedTargets: [[String]] = []
        for ref in alsoRefs {
            guard isNamedRef(ref) else { return .failure(.linkBelowRoot) }
            keys[namedRefKeyPrefix + ref] = kindOnly
            let parts = HostPathBytes.components(bytes: Array(ref.utf8)).map { String(decoding: $0, as: UTF8.self) }
            let joined = parts.joined(separator: "/")
            if !(targets + namedTargets).contains(where: { HostPathBytes.same($0.joined(separator: "/"), joined) }) {
                namedTargets.append(parts)
            }
        }

        // Every directory component of `<C>/<ref>` and `<C>/logs/<ref>` a real directory, the final name a regular file
        // or absent; below an absent component nothing is looked at (git creates it).
        // Keyed by bytes (round 6d): a `String` key would answer for the other normal form of the same name, which on a
        // volume that keeps both is another entry.
        var seen: [HostPathBytes.PathKey: ResolverFiles.Entry] = [:]
        func entry(_ parts: ArraySlice<String>) -> ResolverFiles.Entry {
            let relative = parts.joined(separator: "/")
            let key = HostPathBytes.PathKey(relative)
            if let known = seen[key] { return known }
            let found = ResolverFiles.entry(at: ResolverPath.join(common, relative))
            seen[key] = found
            return found
        }
        func chainHolds(_ parts: [String]) -> Bool {
            guard parts.count >= 2, let top = commonEntries.kind(parts[0]) else { return true }
            guard top == .directory else { return false }
            for end in 2..<parts.count {
                switch entry(parts[..<end]) {
                case .directory: continue
                case .missing: return true
                default: return false
                }
            }
            let last = entry(parts[...])
            return last == .regular || last == .missing
        }
        for parts in targets + namedTargets where !(chainHolds(parts) && chainHolds(["logs"] + parts)) {
            return .failure(.linkBelowRoot)
        }
        guard chainHolds(["refs", "stash"]), chainHolds(["logs", "refs", "stash"]) else { return .failure(.linkBelowRoot) }
        // Round 6i (review Y, Y6h-6; fact Y-F5: a 512 MiB stash reflog made `stash list` hold about 546 MB): git reads a
        // loose ref and a reflog whole. A regular loose ref over `looseRefLimit` (4 KiB; an honest one is one line) or a
        // reflog over `reflogLimit` (64 MiB), by `lstat` (no link followed), is refused as a state Nucleic cannot read
        // (`unreadableState`, M37), as `exceedsConfigLimit` does for the config: HEAD's branch, a ref the call names, the
        // stash, and their reflogs. The refs walk (`ResolverRefs.check`) applies the same limits to every other entry.
        // Not in the after-call comparison (`changed`, `limitingSizes: false`): it looks for a change of kind, and an
        // honest call may grow a reflog.
        // Round 6j (review Y, Y6i-2): BEFORE the D2 reads below, which read a loose ref through `readPointer` (bounded at
        // 4 KiB, over it `linkBelowRoot`): after them the check never saw HEAD's branch or a named ref over the limit. The
        // stash's chain check moved up with it, so the stash is still looked at as a chain first.
        for parts in targets + namedTargets + [["refs", "stash"]] where limitingSizes {
            if entry(parts[...]) == .regular,
               Self.exceedsSize(ResolverPath.join(common, parts.joined(separator: "/")), limit: Self.looseRefLimit)
            {
                return .failure(.unreadableState)
            }
            let log = ["logs"] + parts
            // Round 6k (RJ1-3; H3-D219): the stash's reflog is read backwards for `stash@{n}` like `logs/HEAD` (the
            // curve measured in facts2 B(1)), so it is bounded at `headReflogLimit`; compared by bytes.
            let isStash = HostPathBytes.same(parts.joined(separator: "/"), "refs/stash")
            if entry(log[...]) == .regular,
               Self.exceedsSize(
                   ResolverPath.join(common, log.joined(separator: "/")),
                   limit: isStash ? Self.headReflogLimit : Self.reflogLimit)
            {
                return .failure(.unreadableState)
            }
        }
        // D2: the branch's own loose ref file is no symbolic ref. git follows `ref: <other>` in it and updates the other
        // ref and appends to the other ref's reflog, which nothing here checks (measured on 2.47.3). A missing file (the
        // branch packed, or not yet born) is fine: `packed-refs` holds no symbolic ref. Read by the bounded no-follow read.
        // Round 6d (item 2, delta review 6 R6-3): still refused, an accepted loss for the honest alias (`git symbolic-ref
        // refs/heads/master refs/heads/main` with `master` checked out), now with its own case and text
        // (`symbolicBranch`, M21). A file that cannot be read stays `linkBelowRoot`.
        for parts in targets where entry(parts[...]) == .regular {
            guard case .text(let content) = ResolverFiles.readPointer(
                      ResolverPath.join(common, parts.joined(separator: "/")))
            else { return .failure(.linkBelowRoot) }
            if content.utf8.starts(with: "ref:".utf8) { return .failure(.symbolicBranch) }
        }
        // Round 6f (RB-1 (b)): an `update-ref`'s named ref is no symbolic ref either (git follows `ref: <other>` without
        // `--no-deref`, and appends to the other ref's reflog). Refused as `linkBelowRoot`.
        for parts in namedTargets where entry(parts[...]) == .regular {
            guard case .text(let content) = ResolverFiles.readPointer(
                      ResolverPath.join(common, parts.joined(separator: "/"))),
                  !content.utf8.starts(with: "ref:".utf8)
            else { return .failure(.linkBelowRoot) }
        }
        // The fixed directories git never removes: real directories or absent, whatever `HEAD` names.
        for parts in [["refs", "heads"], ["logs", "refs"], ["logs", "refs", "heads"]] {
            guard commonEntries.kind(parts[0]) == .directory else { continue }
            switch entry(parts[...]) {
            case .directory: keys[parts.joined(separator: "/")] = kindOnly
            case .missing: continue
            default: return .failure(.linkBelowRoot)
            }
        }

        // (d) No direct child of `<C>/objects` is a link (one directory read); `pack` and `info` real directories or absent.
        // Fix round 4, D6: no direct child of `objects/pack` or of `objects/info` is a link either (one directory read
        // each; `objects/pack` up to `maxPackEntries`), and the names git writes in `objects/info` have their kinds.
        if commonEntries.kind("objects") == .directory {
            let objectsPath = ResolverPath.join(common, "objects")
            guard let objects = listing(objectsPath), !objects.hasLink,
                  absentOr(objects.kind("pack"), .directory), absentOr(objects.kind("info"), .directory)
            else { return .failure(.linkBelowRoot) }
            if objects.kind("pack") == .directory {
                keys["objects/pack"] = kindOnly
                // Round 6d (item 2, T1, R6-9): over the bound is `tooManyPacks` (M25: `git repack -a -d`); a link or an
                // unreadable folder stays `linkBelowRoot`.
                switch listingResult(ResolverPath.join(objectsPath, "pack"), limit: maxPackEntries) {
                case .listed(let pack): if pack.hasLink { return .failure(.linkBelowRoot) }
                case .tooMany: return .failure(.tooManyPacks)
                case .refused: return .failure(.linkBelowRoot)
                }
            }
            if objects.kind("info") == .directory {
                keys["objects/info"] = kindOnly
                guard let info = listing(ResolverPath.join(objectsPath, "info")), !info.hasLink,
                      absentOr(info.kind("commit-graphs"), .directory),
                      objectInfoFiles.allSatisfy({ absentOr(info.kind($0), .regular) })
                else { return .failure(.linkBelowRoot) }
                // Item 2: the alternates file absent, or holding no entry. Round 6d (item 2, T1): one that names another
                // object store is `sharedObjectStore` (M23: repack, then delete the file); a link, a FIFO or an
                // oversized or unreadable file stays `linkBelowRoot`.
                switch alternates(common) {
                case .absent: break
                case .noEntry(let identity): keys[alternatesKey] = identity
                case .entries: return .failure(.sharedObjectStore)
                case .refused: return .failure(.linkBelowRoot)
                }
            }
        }
        // Round 6e (review A2, A2-4): the walk of `<C>/lfs` round 6d made here (on every inspection, at least five times
        // per git call inside a root) is gone. It runs at most once per git call, and only for a call that can start
        // git-lfs: `HostGitLocationResolver.lfsStorageRefusal(for:arguments:filterReachesGit:trust:)`.
        return .success(keys)
    }

    /// The after-call comparison (section 3.5.4): true when the names no longer pass `inspect` (with the ref recorded at
    /// the check checked as well as the one `HEAD` names now), when a fixed directory present at the check is gone, or when
    /// the alternates file appeared, disappeared or is another file. Kinds only: a file git replaced by a rename, or one
    /// that appeared or disappeared as a regular file, is not a change.
    static func changed(_ location: HostGitLocation, since recorded: [String: SessionFileOpen.Identity]) -> Bool {
        let prefix = Array(targetKeyPrefix.utf8)
        let target = recorded.keys.first { $0.utf8.starts(with: prefix) }
            .map { String(decoding: Array($0.utf8.dropFirst(prefix.count)), as: UTF8.self) }
        // Round 6f (RB-1 (b)): the refs an `update-ref` named at the check, looked at again (after the call each is a
        // plain ref, or absent after `-d`).
        let namedPrefix = Array(namedRefKeyPrefix.utf8)
        let namedRefs = recorded.keys.filter { $0.utf8.starts(with: namedPrefix) }
            .map { String(decoding: Array($0.utf8.dropFirst(namedPrefix.count)), as: UTF8.self) }
            .sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
        guard case .success(let now) = inspect(location, alsoTarget: target, alsoRefs: namedRefs, limitingSizes: false)
        else { return true }
        for key in fixedDirectoryKeys(location) where recorded[key] != nil && now[key] == nil { return true }
        return recorded[alternatesKey] != now[alternatesKey]
    }

    /// The directories a present-then-absent of which is a change: git never removes them. The branch's own directories
    /// below `refs/heads` and `logs/refs/heads` are not among them: git removes them when it deletes the branch.
    static func fixedDirectoryKeys(_ location: HostGitLocation) -> [String] {
        var keys = ["objects/pack", "objects/info", "refs/heads", "logs/refs", "logs/refs/heads"]
        if location.isLinkedWorktree, let admin = adminKey(location) { keys.append(admin + "/logs") }
        return keys
    }

    /// `worktrees/<name>` for a linked worktree's `T` (lexically `<C>/worktrees/<name>`, checked by `checkShape`).
    static func adminKey(_ location: HostGitLocation) -> String? {
        ResolverPath.components(ofAbsolute: location.gitDirectory)?.last.map { "worktrees/" + $0 }
    }

    static func absentOr(_ kind: ResolverFiles.Entry?, _ wanted: ResolverFiles.Entry) -> Bool {
        kind == nil || kind == wanted
    }

    /// The stub git writes (`write_file`, with a trailing `\n`, which the pointer read drops) in a reftable repository's
    /// `HEAD`, in `C` and in a linked worktree's `T` (measured on 2.47.3), so that an older git fails; git never rewrites
    /// it afterwards (measured: commit, checkout, fetch, `worktree add`). Round 6d (item 1): inside an agent-writable root
    /// it refuses the location (`HostGitLocationRefusal.reftable`). Fix round 6c's acceptance of the whole reftable shape
    /// (`holdsReftable`, E20) is removed: `tables.list` names paths git deletes and locks through (delta review 6, R6-1).
    static let reftableHeadStub = "ref: refs/heads/.invalid"

    /// `HEAD`'s content as git reads it (`files-backend.c`: `read_ref_internal` reads the file and `strbuf_rtrim`s it;
    /// `parse_loose_ref_contents` takes `ref:` and skips `isspace` after it), by bytes. git's `isspace` (`ctype.c`,
    /// `GIT_SPACE`) is space, `\t`, `\n` and `\r` only: a `\v` or `\f` stays in the name (fix round 4, D4; measured on
    /// 2.47.3, git then writes `refs/heads/main<FF>` and appends to its reflog). The ref must be a local branch,
    /// `refs/heads/<…>` (D3: `refs/worktree/…`, `refs/bisect/…` and `refs/rewritten/…` live below a linked worktree's own
    /// admin directory, other namespaces are never the app's `HEAD`), and well formed (`refnameIsWellFormed`).
    static func headTarget(_ content: String) -> HeadTarget {
        let bytes = Array(content.utf8)
        let prefix = Array("ref:".utf8)
        guard bytes.starts(with: prefix) else { return .noRef }
        let gitSpace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        var target = bytes[prefix.count...]
        while let first = target.first, gitSpace.contains(first) { target = target.dropFirst() }
        while let last = target.last, gitSpace.contains(last) { target = target.dropLast() }
        let branchPrefix = Array("refs/heads/".utf8)
        guard target.starts(with: branchPrefix), target.count > branchPrefix.count, refnameIsWellFormed(target),
              HostPathBytes.validUTF8(target) != nil
        else { return .invalid }
        // Cut at the byte 0x2F (round 6d, item 12): a component that starts with a combining mark (`refs/heads/a/\u{301}b`)
        // must stay its own component, so that `a` is checked as a directory; a `Character` split merged it with the
        // slash and left the link at `a` unchecked.
        return .ref(HostPathBytes.components(bytes: Array(target)).map { String(decoding: $0, as: UTF8.self) })
    }

    /// git's `check_refname_format` with no flags (`refs.c`: `refname_disposition`, `check_refname_component`,
    /// `check_or_sanitize_refname`), ported for what matters to a path: not `@` alone; no empty component (so no leading,
    /// trailing or doubled `/`); no component that starts with `.` or ends with `.lock`; no `..` and no `@{` anywhere; no
    /// control byte (below 0x20, and 0x7F), space, `:`, `?`, `[`, `\`, `^`, `~` or `*`; not ending with `.`. Bytes from 0x80
    /// on are allowed, as git allows them. git does not apply this to the target of a symbolic `HEAD` when it writes
    /// (measured: `ref: refs/heads/ma in` commits onto `ma in`), so refusing it is stricter than git, never looser.
    static func refnameIsWellFormed(_ name: ArraySlice<UInt8>) -> Bool {
        guard !name.isEmpty, !name.elementsEqual("@".utf8) else { return false }
        let forbidden: Set<UInt8> = [0x20, 0x3A, 0x3F, 0x5B, 0x5C, 0x5E, 0x7E, 0x2A, 0x7F]   // SP : ? [ \ ^ ~ * DEL
        var previous: UInt8 = 0
        for byte in name {
            if byte < 0x20 || forbidden.contains(byte) { return false }
            if byte == 0x2E, previous == 0x2E { return false }   // ..
            if byte == 0x7B, previous == 0x40 { return false }   // @{
            previous = byte
        }
        if name.last == 0x2E { return false }
        for component in name.split(separator: 0x2F, omittingEmptySubsequences: false) {
            if component.isEmpty || component.first == 0x2E { return false }
            if component.count >= 5, component.suffix(5).elementsEqual(".lock".utf8) { return false }
        }
        return true
    }

    /// Item 2: `<C>/objects/info/alternates`, opened without following a link and without blocking on a FIFO
    /// (`SessionFileOpen.openExisting`), at most `pointerReadLimit` bytes; the identity recorded is the `fstat` of that
    /// same descriptor, so the file checked is the file recorded.
    static func alternates(_ common: String) -> Alternates {
        let path = ResolverPath.join(common, alternatesKey)
        let limit = HostGitLocationResolver.pointerReadLimit
        #if os(Windows)
        let data: Data
        do {
            data = try SessionFileOpen.readRegularFile(path, limit: limit)
        } catch let failure as SessionFileOpen.Failure {
            return failure.isMissing ? .absent : .refused
        } catch {
            return .refused
        }
        guard holdsNoEntry(data) else { return .entries }
        guard let identity = ResolverFiles.lstatIdentity(path) else { return .refused }
        return .noEntry(identity)
        #else
        let descriptor: Int32
        do {
            descriptor = try SessionFileOpen.openExisting(path, .read)
        } catch let failure as SessionFileOpen.Failure {
            return failure.isMissing ? .absent : .refused
        } catch {
            return .refused
        }
        defer { _ = close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size >= 0, info.st_size <= limit else { return .refused }
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: limit + 1)
        while bytes.count <= limit {
            let wanted = limit + 1 - bytes.count
            let count = chunk.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, wanted) }
            if count < 0 {
                if errno == EINTR { continue }
                return .refused
            }
            if count == 0 { break }
            bytes.append(contentsOf: chunk[0..<count])
        }
        guard bytes.count <= limit else { return .refused }
        // Round 6d (item 2): a regular file within the bound that names another store is a shared object store.
        guard holdsNoEntry(Data(bytes)) else { return .entries }
        return .noEntry(SessionFileOpen.Identity(info))
        #endif
    }

    /// git's own parsing of the file (`read_info_alternates` -> `link_alt_odb_entries(alt, '\n', …)` ->
    /// `parse_alt_odb_entry`, in `object-file.c`; `odb.c` in later versions): it is cut at `\n`; a part that starts with
    /// `#` is a comment, an empty part is skipped, and every other part is an entry: an absolute path, a path relative to
    /// the object directory, or a C-quoted path when it starts with `"` (a quoted entry can run past a `\n`, but it can only
    /// start where a part starts, so a file whose every part is empty or a comment has none). A part of white space or a
    /// lone `\r` is an entry too. git stops at a NUL byte; this reads past it, which is only stricter.
    static func holdsNoEntry(_ data: Data) -> Bool {
        data.split(separator: 0x0A, omittingEmptySubsequences: true).allSatisfy { $0.first == 0x23 }
    }

    /// One read of the directory at `path` through a descriptor opened without following a link at its last component
    /// (`O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK`), each entry's kind from the read itself (`d_type`), with an `fstatat`
    /// (`AT_SYMLINK_NOFOLLOW`) only where the file system gives none. Nil when it cannot be opened or read, or holds more
    /// than `limit` entries. A link whose decoded name is exactly in `allowingLinks` does not set `hasLink` (exact on
    /// purpose: a miss there refuses more; a name that is not valid UTF-8 decodes with a replacement character, so it never
    /// equals an ASCII name there).
    ///
    /// Fix round 4, D1: entries are keyed by folded name (`Listing.kind(_:)` looks a name up the same way), and the listing
    /// is nil when two entries fold alike or a name holds a byte outside ASCII. On a volume that ignores letter case the
    /// first cannot happen and the fold finds the entry git opens; on one that keeps case two entries such as `logs` and
    /// `LOGS` would leave it open which one is checked, and honest git never makes them (the names this checks are git's
    /// own; another program's file in `.git` colliding with one of them is refused as well, which is right for them: the
    /// app cannot tell which one git would use on another volume). Outside ASCII, the volume's case folding goes beyond
    /// lower-casing (`ſ` folds to `s`, so `logſ` is `logs` to git on such a volume); the app's fold is the full case fold
    /// since round 6k and takes it too, a name outside ASCII is refused anyway, and git writes no such name in these
    /// directories.
    ///
    /// Round 6d (item 12): each name is taken as the bytes `readdir` gives; one that is not valid UTF-8 refuses the
    /// listing (never decoded with a replacement character), and `.`/`..` and the allowed links are compared by bytes.
    static func listing(
        _ path: String, allowingLinks: Set<String> = [], limit: Int = maxEntries
    ) -> Listing? {
        guard case .listed(let result) = listingResult(path, allowingLinks: allowingLinks, limit: limit) else {
            return nil
        }
        return result
    }

    /// `listing`, telling a folder over the bound (`tooMany`) apart from every other failure (round 6d, item 2).
    static func listingResult(
        _ path: String, allowingLinks: Set<String> = [], limit: Int = maxEntries
    ) -> ListingResult {
        var result = Listing()
        func add(_ name: String, _ kind: ResolverFiles.Entry) -> Bool {
            guard name.utf8.allSatisfy({ $0 < 0x80 }) else { return false }
            let key = ResolverPath.folded(name)
            guard result.kinds[key] == nil else { return false }
            if case .link = kind, !allowingLinks.contains(where: { HostPathBytes.same($0, name) }) {
                result.hasLink = true
            }
            result.kinds[key] = kind
            return true
        }
        #if os(Windows)
        guard ResolverFiles.entry(at: path) == .directory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: path)
        else { return .refused }
        guard names.count <= limit else { return .tooMany }
        for name in names {
            let kind = ResolverFiles.entry(at: ResolverPath.join(path, name))
            if kind != .missing, !add(name, kind) { return .refused }
        }
        return .listed(result)
        #else
        var descriptor: Int32
        repeat {
            descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else { return .refused }
        // `fdopendir` owns the descriptor from here; `closedir` closes it.
        guard let stream = fdopendir(descriptor) else {
            _ = close(descriptor)
            return .refused
        }
        defer { _ = closedir(stream) }
        var count = 0
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { return .refused }
                break
            }
            let type = item.pointee.d_type
            let (bytes, kind): ([UInt8], ResolverFiles.Entry) = withUnsafePointer(to: &item.pointee.d_name) { tuple in
                let raw = UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                let bytes = UnsafeBufferPointer(start: raw, count: strlen(raw)).map { UInt8(bitPattern: $0) }
                // The `DT_*` values are the same on Darwin and Linux.
                switch type {
                case 4: return (bytes, .directory)       // DT_DIR
                case 8: return (bytes, .regular)         // DT_REG
                case 10: return (bytes, .link(nil))      // DT_LNK
                case 0:                                  // DT_UNKNOWN: ask, without following
                    var info = stat()
                    guard fstatat(dirfd(stream), raw, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        return (bytes, errno == ENOENT ? .missing : .other)
                    }
                    return (bytes, ResolverNames.entryKind(ofMode: info.st_mode))
                default: return (bytes, .other)          // FIFO, socket, character or block device, whiteout
                }
            }
            if bytes == [0x2E] || bytes == [0x2E, 0x2E] || kind == .missing { continue }
            count += 1
            guard count <= limit else { return .tooMany }
            guard let name = HostPathBytes.validUTF8(bytes), add(name, kind) else { return .refused }
        }
        return .listed(result)
        #endif
    }

    #if !os(Windows)
    static func entryKind(ofMode mode: mode_t) -> ResolverFiles.Entry {
        switch mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .regular
        case S_IFLNK: return .link(nil)
        default: return .other
        }
    }
    #endif
}

/// Step 5b's walk of every ref and reflog (fix round 4, D5), for the verbs that update refs other than the current
/// branch's and the stash's (`ResolverCall.updatesOtherRefs`). A push or a fetch updates the remote-tracking refs its
/// refspecs map to and appends to their reflogs, through a link planted at any level (measured on 2.47.3, also under
/// `core.logAllRefUpdates=false`); the refspecs come from the repository's carried `remote.*.fetch`, so the ref can be any
/// ref. For those verbs `<C>/refs` and `<C>/logs/refs` (and, for a linked worktree, `<T>/refs` and `<T>/logs/refs`, where
/// the per-worktree refs live) are walked completely through descriptors opened without following a link: every entry at
/// every depth is a real directory or a regular file. Bounds, over all the walks of one check together: `maxEntries`
/// entries and `maxDepth` levels; above either the call is refused (an honest repository with that many loose refs and
/// reflogs packs its refs, `git pack-refs --all`, and expires its reflogs, `git reflog expire --expire=now --all`).
///
/// `resolve` walks for those verbs. The identity taken for the same call walks again, records `walkedKey`, and the
/// after-call check walks again exactly when the key is present. The identity is told the call by its argument list
/// (`identity(of:forCall:)`); nothing is handed from one call to the next, so no thread, task or suspension point matters.
/// An identity taken with no argument list (the default) does not walk.
///
/// Cost, only for those verbs: per directory one `openat`, one `fstat` (`fdopendir`), the `getdents` calls (one per few
/// hundred entries) and one `close`; an `fstatat` per entry only where the file system gives no entry type. For 1,000
/// loose refs in `refs/heads` and their 1,000 reflogs (seven directories: `refs`, `heads`, `tags`, `remotes`,
/// `remotes/origin`, `logs/refs`, `logs/refs/heads`, plus `logs`), about 45 system calls per walk; three walks per
/// runner call (`resolve`, the identity, the after-call check), four with the check just before the spawn.
private enum ResolverRefs {
    /// Entries visited, over all the walks of one check: the one constant the refusal's text quotes (round 6d,
    /// `HostGitLocationRefusal.refEntryLimit`).
    static let maxEntries = HostGitLocationRefusal.refEntryLimit
    /// Directory levels below `refs` (or `logs/refs`), `refs` itself the first.
    static let maxDepth = 32
    /// The identity's key that says the walk was made at the check. It holds a `:`, so it never equals a path key.
    static let walkedKey = "5b:refs-walked"

    /// `check(location) == nil`.
    static func holdNoLink(_ location: HostGitLocation) -> Bool {
        check(location, limitingSizes: false) == nil
    }

    /// Round 6d (item 8b): the same walk over `<base>/<components…>` (an absent start is fine) with its own budget of
    /// `limit` entries; true when every entry is a real directory or a regular file within the bounds.
    static func treeHoldsNoLink(_ base: String, _ components: [String], limit: Int) -> Bool {
        treeOutcome(base, components, limit: limit) == .holds
    }

    /// What one walk of a tree found (round 6e, review A2, A2-4: the bound told apart from a link).
    enum TreeOutcome: Equatable {
        /// Every entry a real directory or a regular file, within the bounds (or the start absent).
        case holds
        /// More than the walk's budget of entries; nothing else was found before it ran out.
        case tooMany
        /// A link, a FIFO, a socket, a device, a folder deeper than `maxDepth`, or one that could not be opened or read.
        case refused
    }

    /// `treeHoldsNoLink`, telling the bound apart. The walk counts an entry before it looks at it, so a walk that
    /// stopped with the budget below zero stopped at the bound and nowhere else (as `check`).
    static func treeOutcome(_ base: String, _ components: [String], limit: Int) -> TreeOutcome {
        var budget = limit
        var oversized = false
        if walk(base, components, &budget, sizeLimit: nil, oversized: &oversized) { return .holds }
        return budget < 0 ? .tooMany : .refused
    }

    /// Nil when every entry below `<C>/refs` and `<C>/logs/refs` (and `<T>/refs`, `<T>/logs/refs`) is a real directory
    /// or a regular file, within the bounds; an absent start is fine. Round 6d (item 2; honest-use review T1, H2-4): more
    /// than `maxEntries` entries is `tooManyRefs` (M24: `git pack-refs --all`, then expire old reflogs); a link, a FIFO,
    /// a device, a folder deeper than `maxDepth` or one that cannot be read stays `linkBelowRoot`. The walk counts an
    /// entry before it looks at it, so a walk that stopped with the budget below zero stopped at the bound and nowhere else.
    ///
    /// Round 6i (review Y, Y6h-6): a regular entry larger than `ResolverNames.looseRefLimit` below `refs`, or than
    /// `ResolverNames.reflogLimit` below `logs/refs`, by `fstatat` without following, is `unreadableState` (M37): git reads
    /// a loose ref or a reflog whole.
    /// `limitingSizes: false` (the identity's and the after-call walk, `holdNoLink`) leaves the sizes out: those walks
    /// look for a change of kind, and an honest call may grow a reflog.
    static func check(_ location: HostGitLocation, limitingSizes: Bool = true) -> HostGitLocationRefusal? {
        var budget = maxEntries
        var oversized = false
        let refs: Int? = limitingSizes ? ResolverNames.looseRefLimit : nil
        let logs: Int? = limitingSizes ? ResolverNames.reflogLimit : nil
        var starts: [(base: String, components: [String], sizeLimit: Int?)] = [
            (location.commonDirectory, ["refs"], refs), (location.commonDirectory, ["logs", "refs"], logs),
        ]
        if location.isLinkedWorktree, !ResolverPath.sameBytes(location.gitDirectory, location.commonDirectory) {
            starts += [(location.gitDirectory, ["refs"], refs), (location.gitDirectory, ["logs", "refs"], logs)]
        }
        for start in starts
        where !walk(start.base, start.components, &budget, sizeLimit: start.sizeLimit, oversized: &oversized) {
            if oversized { return .unreadableState }
            return budget < 0 ? .tooManyRefs : .linkBelowRoot
        }
        return nil
    }

    #if os(Windows)
    private static func walk(
        _ base: String, _ components: [String], _ budget: inout Int, sizeLimit: Int?, oversized: inout Bool
    ) -> Bool {
        var path = base
        for component in components {
            path = ResolverPath.join(path, component)
            switch ResolverFiles.entry(at: path) {
            case .missing: return true
            case .directory: continue
            default: return false
            }
        }
        return walkDirectory(path, depth: 1, &budget, sizeLimit: sizeLimit, oversized: &oversized)
    }

    private static func walkDirectory(
        _ path: String, depth: Int, _ budget: inout Int, sizeLimit: Int?, oversized: inout Bool
    ) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        for name in names {
            budget -= 1
            guard budget >= 0 else { return false }
            let child = ResolverPath.join(path, name)
            switch ResolverFiles.entry(at: child) {
            case .regular:
                if let sizeLimit, !ResolverNames.gitIgnoresRefEntryName(Array(name.utf8)),
                   ResolverNames.exceedsSize(child, limit: sizeLimit)
                {
                    oversized = true
                    return false
                }
                continue
            case .missing:
                continue
            case .directory:
                guard depth < maxDepth,
                      walkDirectory(child, depth: depth + 1, &budget, sizeLimit: sizeLimit, oversized: &oversized)
                else { return false }
            default:
                return false
            }
        }
        return true
    }
    #else
    private static let openFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC

    private static func retrying(_ call: () -> Int32) -> Int32 {
        var descriptor: Int32
        repeat {
            descriptor = call()
        } while descriptor < 0 && errno == EINTR
        return descriptor
    }

    /// Opens `base` and then each of `components` below it without following a link (a link or a file there: refused;
    /// absent: nothing to walk), and walks what it reaches.
    private static func walk(
        _ base: String, _ components: [String], _ budget: inout Int, sizeLimit: Int?, oversized: inout Bool
    ) -> Bool {
        var descriptor = retrying { open(base, openFlags) }
        guard descriptor >= 0 else { return false }
        for component in components {
            let next = retrying { openat(descriptor, component, openFlags) }
            let failure = errno
            _ = close(descriptor)
            guard next >= 0 else { return failure == ENOENT }
            descriptor = next
        }
        return walkDirectory(descriptor, depth: 1, &budget, sizeLimit: sizeLimit, oversized: &oversized)
    }

    /// Walks the directory open at `descriptor` (owned from here: `fdopendir`, then `closedir`). Round 6i (Y6h-6): with
    /// `sizeLimit`, a regular entry larger than it sets `oversized` and ends the walk (false).
    private static func walkDirectory(
        _ descriptor: Int32, depth: Int, _ budget: inout Int, sizeLimit: Int?, oversized: inout Bool
    ) -> Bool {
        guard let stream = fdopendir(descriptor) else {
            _ = close(descriptor)
            return false
        }
        defer { _ = closedir(stream) }
        while true {
            errno = 0
            guard let item = readdir(stream) else { return errno == 0 }
            let type = item.pointee.d_type
            let name: [CChar] = withUnsafePointer(to: &item.pointee.d_name) { tuple in
                let raw = UnsafeRawPointer(tuple).assumingMemoryBound(to: CChar.self)
                return Array(UnsafeBufferPointer(start: raw, count: strlen(raw) + 1))
            }
            if name == [0x2E, 0] || name == [0x2E, 0x2E, 0] { continue }
            budget -= 1
            guard budget >= 0 else { return false }
            let kind: ResolverFiles.Entry
            switch type {
            case 4: kind = .directory                     // DT_DIR
            case 8: kind = .regular                       // DT_REG
            case 0:                                       // DT_UNKNOWN: ask, without following
                var info = stat()
                guard fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    if errno == ENOENT { continue }       // removed meanwhile
                    return false
                }
                kind = ResolverNames.entryKind(ofMode: info.st_mode)
            default: return false                         // a link, a FIFO, a socket, a device
            }
            switch kind {
            case .regular:
                // Round 6i (Y6h-6): the size, by `fstatat` without following (only where a limit applies).
                // Round 6j (Y6i-3, H3-D191): not for a name git never reads as a ref (`.DS_Store`, `x.lock`); the kind check
                // above stays. `name` carries its terminating NUL.
                if let sizeLimit,
                   !ResolverNames.gitIgnoresRefEntryName(name.dropLast().map { UInt8(truncatingIfNeeded: $0) })
                {
                    var info = stat()
                    guard fstatat(dirfd(stream), name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                        if errno == ENOENT { continue }   // removed meanwhile
                        return false
                    }
                    if Int64(info.st_size) > Int64(sizeLimit) {
                        oversized = true
                        return false
                    }
                }
                continue
            case .directory:
                guard depth < maxDepth else { return false }
                let child = retrying { openat(dirfd(stream), name, openFlags) }
                if child < 0 {
                    if errno == ENOENT { continue }       // removed meanwhile
                    return false                          // replaced by a link (ELOOP) or a file (ENOTDIR)
                }
                guard walkDirectory(child, depth: depth + 1, &budget, sizeLimit: sizeLimit, oversized: &oversized)
                else { return false }
            default:
                return false
            }
        }
    }
    #endif
}

extension HostGitLocationResolver {
    /// Round 6g (review RC, RC6f-10): whether `symbolic-ref`'s arguments after the verb write (the resolver's own rule,
    /// `ResolverCall.symbolicRefWrites`), for `HostGitHardening`'s read-form test.
    static func symbolicRefWrites(_ rest: [String]) -> Bool { ResolverCall.symbolicRefWrites(rest) }

    #if DEBUG
    /// Round 6i (supervisor's item, the firmlink fold): records `location` as found inside a root, as `resolve` does for a
    /// location inside one (`ResolverInside.remember`). Tests only; the set lives for the process.
    static func testRememberFoundInside(_ location: HostGitLocation) { ResolverInside.remember(location) }
    #endif
}
