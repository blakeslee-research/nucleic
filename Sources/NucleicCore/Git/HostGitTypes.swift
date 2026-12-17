import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// The value types every host-git part shares (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, section 4.1).

/// The class of a git call (section 3.3).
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
    /// The newest release the rule was checked against; any 2.56.x is at or below it.
    static let ceiling = HostGitVersion(major: 2, minor: 56, patch: Int.max)

    /// "git version 2.39.5 (Apple Git-154)", "git version 2.47.1.windows.1", … Nil when unparseable.
    static func parse(_ versionOutput: String) -> HostGitVersion? {
        let text = versionOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = text.split(whereSeparator: \.isNewline).first else { return nil }
        let prefix = "git version "
        guard line.hasPrefix(prefix) else { return nil }
        guard let token = line.dropFirst(prefix.count).split(separator: " ").first else { return nil }
        // "2.39.5", "2.47.1.windows.1", "2.53.0-rc0": major and minor must be numbers; the patch is the third
        // component's leading digits (0 when there are none or no third component).
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, let major = Self.number(parts[0]), let minor = Self.number(parts[1]) else { return nil }
        var patch = 0
        if parts.count >= 3, let leading = Self.number(parts[2].prefix(while: { $0.isASCII && $0.isNumber })) {
            patch = leading
        }
        return HostGitVersion(major: major, minor: minor, patch: patch)
    }

    static func < (lhs: HostGitVersion, rhs: HostGitVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    var description: String {
        // The ceiling's patch is `Int.max`, which stands for "any 2.56.x".
        patch == Int.max ? "\(major).\(minor).x" : "\(major).\(minor).\(patch)"
    }

    /// A run of 1 to 9 ASCII digits; nil otherwise.
    private static func number(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.count <= 9, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(text)
    }
}

/// What the running git's version means for pin row b (section 3.4). Nothing is refused by version; the value decides only
/// whether row b is emitted and what LOG1's `hooks=` field says.
enum HostGitHookPolicy: String, Sendable, Equatable, CaseIterable {
    case none                                   // up to 2.53.x: no configured hooks exist
    case perNameOnly = "per-name"               // 2.54.x: no event switch exists; row b is not emitted
    case pinEventSwitches = "pinned"            // 2.55 and later, and unknown (nil): row b is emitted

    static func forVersion(_ version: HostGitVersion?) -> HostGitHookPolicy {
        guard let version else { return .pinEventSwitches }
        if version < HostGitVersion.configHooksIntroduced { return HostGitHookPolicy.none }
        if version < HostGitVersion.eventSwitchIntroduced { return .perNameOnly }
        return .pinEventSwitches
    }
}

/// Section 3.1 step 2. Decided from the resolved file name: `git`/`git.exe`, `gh`/`gh.exe`, anything else.
enum HostGitExecutableKind: String, Sendable, Equatable, CaseIterable {
    case git
    case gh
    case passThrough = "pass-through"

    static func of(resolvedPath: String) -> HostGitExecutableKind {
        let name = resolvedPath.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        switch name {
        case "git": return .git
        case "gh": return .gh
        default: break
        }
        // Windows names are case-insensitive: `git.exe`, `Git.EXE`.
        switch name.lowercased() {
        case "git.exe": return .git
        case "gh.exe": return .gh
        default: return .passThrough
        }
    }
}

/// Section 3.3: where a git call runs.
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
    /// An entry `S/config` or `S/global` cannot hold safely, or the read-back differed (3.12.2).
    case unwritableEntry = "unwritable-entry"
    /// The repository's own excludes or attributes file lies in another agent-writable folder; only the staging verbs are
    /// refused (M11b, 3.12.2).
    case excludesOutsideRepository = "excludes-outside"
    /// More than 16 repository filter names for row g of 3.6.1.
    case tooManyFilters = "too-many-filters"
    /// Round 6d (honest-use review T4, delta review 7 F1): the user's OWN global `core.excludesFile` or
    /// `core.attributesFile`, or git's default file for it when the user sets none (`git/ignore`, `git/attributes` under
    /// `$XDG_CONFIG_HOME` or `~/.config`), lies inside an agent-writable root. Only the staging verbs are refused, as for
    /// `excludesOutsideRepository`, but in every repository (M27).
    case usersExcludesInsideRoot = "users-excludes-inside"
    /// Round 6d (T5, delta review 7 F6): `P/.lock` was not taken within `HostGitRepositoryLock.fileLockWaitBound`, so
    /// another Nucleic process (a release, canary or development build) is working in this repository (M26). Every
    /// other cause of an unwritten copy stays `buildFailed`.
    case repositoryBusy = "busy"
    /// Round 6e (review A2, A2-7): the user's own global `core.excludesFile` is written in a form Nucleic cannot place
    /// (`~<name>/…`, git's `%(prefix)`, a relative path, or no value at all). Only the staging verbs are refused (M35),
    /// never a silent empty file in its place.
    case usersExcludesFileForm = "users-excludes-form"
    /// Round 6e (A2-7): the same for the user's own global `core.attributesFile` (M35).
    case usersAttributesFileForm = "users-attributes-form"

    /// The notice's `detail` for this failure (kind `profileUnavailable`, and `excludesOutside` for the staging
    /// failures): the raw value, which the banner maps back with `init(rawValue:)`.
    var detailCode: String { rawValue }

    /// True for the failures that refuse only the staging verbs (M11b, M27, M35); the profile is otherwise usable.
    var refusesStagingOnly: Bool {
        self == .excludesOutsideRepository || self == .usersExcludesInsideRoot || self == .usersExcludesFileForm
            || self == .usersAttributesFileForm
    }
}

/// A resolved git (or gh, or git-lfs) program.
struct HostGitExecutable: Sendable, Equatable {
    /// Absolute and `realpath`-resolved; outside every agent-writable root.
    let path: String
    /// Nil for gh and git-lfs, and for a git whose version could not be parsed.
    let version: HostGitVersion?

    var isAboveCeiling: Bool {
        guard let version else { return false }
        return version > HostGitVersion.ceiling
    }

    var hookPolicy: HostGitHookPolicy {
        HostGitHookPolicy.forVersion(version)
    }
}

/// Section 3.2. Built from the app's records only.
struct HostGitTrustSnapshot: Sendable, Equatable {
    /// `<bounded-canonical project.rootPath>/.git` for every known project (section 3.2).
    let recordedCommonDirectories: Set<String>
    /// Canonical; the control base, the sessions root, and each sandboxed project's root and worktree base.
    let agentWritableRoots: [String]
    /// Section 3.6.6: recorded common directories whose every project has `sandbox == nil`, is not Nucleic Control, and
    /// whose root lies outside every agent-writable root. A subset of `recordedCommonDirectories`.
    let exemptCommonDirectories: Set<String>
    /// Round 6h (W7, `.orchestra-notes/h3-6h-perf-probe.md`): `agentWritableRoots` in folded form, built once here and never
    /// changed (every stored property is a `let`), so a containment check folds the path once instead of every root. Derived
    /// data: not part of `==`.
    let rootIndex: HostGitTrustRootIndex
    /// Round 6i (H3-D175): the repository hashes (`HostGitNotices.repositoryHash(commonDirectory:)`, over the recorded
    /// spellings of the common directory) of the repositories whose project's chats run on the Mac without a sandbox
    /// (`sandbox?.enabled != true` and not Nucleic Control). A text that would name a git command for a chat's agent
    /// withholds it for these (`HostGitRefusal.withAgentRoute`). Hashes are ASCII hex: `Set` equality is byte equality.
    let hostRunRepositoryHashes: Set<String>
    /// Round 6j (P3, the owner's rule "host-run wins"): for each host-run hash, the ids of the projects that made it
    /// host-run. A merge (`merging`) re-decides only the projects it is given, by id: a hash leaves
    /// `hostRunRepositoryHashes` only when it had recorded holders, all of them were given again as not host-run (a project
    /// that turned its sandbox on) and none is left; a hash with no recorded holder never leaves in a merge (it cannot be
    /// known whether another project still runs the repository on the Mac). Internal bookkeeping: not part of `==` (like
    /// the index), part of `hasSameBytes` (a write that changes only the holders must land), carried by every path that
    /// builds a snapshot.
    let hostRunHolders: [String: Set<ProjectID>]

    /// The three sets; the root index is built from `agentWritableRoots` (one fold per root). Round 6i: the host-run
    /// hashes, defaulted (empty), last. Round 6j: and their holders, defaulted (none).
    init(
        recordedCommonDirectories: Set<String>, agentWritableRoots: [String], exemptCommonDirectories: Set<String>,
        hostRunRepositoryHashes: Set<String> = [], hostRunHolders: [String: Set<ProjectID>] = [:]
    ) {
        self.init(
            recordedCommonDirectories: recordedCommonDirectories, agentWritableRoots: agentWritableRoots,
            exemptCommonDirectories: exemptCommonDirectories, rootIndex: HostGitTrustRootIndex(roots: agentWritableRoots),
            hostRunRepositoryHashes: hostRunRepositoryHashes, hostRunHolders: hostRunHolders)
    }

    /// `rootIndex` must be `HostGitTrustRootIndex(roots: agentWritableRoots)`: private, so that only this struct, which
    /// built the index from these very roots, can hand one in.
    private init(
        recordedCommonDirectories: Set<String>, agentWritableRoots: [String], exemptCommonDirectories: Set<String>,
        rootIndex: HostGitTrustRootIndex, hostRunRepositoryHashes: Set<String> = [],
        hostRunHolders: [String: Set<ProjectID>] = [:]
    ) {
        self.recordedCommonDirectories = recordedCommonDirectories
        self.agentWritableRoots = agentWritableRoots
        self.exemptCommonDirectories = exemptCommonDirectories
        self.rootIndex = rootIndex
        self.hostRunRepositoryHashes = hostRunRepositoryHashes
        self.hostRunHolders = hostRunHolders
    }

    /// The meaning synthesis gave before round 6h: the three sets, compared as `String`s (canonical equivalence), and
    /// (round 6i) the host-run hashes. The index is derived from `agentWritableRoots` and is left out.
    static func == (lhs: HostGitTrustSnapshot, rhs: HostGitTrustSnapshot) -> Bool {
        lhs.recordedCommonDirectories == rhs.recordedCommonDirectories
            && lhs.agentWritableRoots == rhs.agentWritableRoots
            && lhs.exemptCommonDirectories == rhs.exemptCommonDirectories
            && lhs.hostRunRepositoryHashes == rhs.hostRunRepositoryHashes
    }

    /// Round 6i (H3-D175): the chats of the project whose repository has this hash run on the Mac without a sandbox. Nil
    /// (a refusal that carries no hash and no route key) is false: such a text keeps the sandboxed form. The ONE switch of
    /// H3-D175. Round 6j (H3-D188): the key a refusal with no repository carries when its folder lies outside every
    /// agent-writable folder (`HostGitRefusal.outsideAgentFoldersRouteKey`) answers true too: no sandbox mounts that
    /// folder, so no agent can act there "in its sandbox" and the route is withheld.
    func agentsRunOnHost(repositoryHash: String?) -> Bool {
        guard let repositoryHash else { return false }
        return repositoryHash == HostGitRefusal.outsideAgentFoldersRouteKey
            || hostRunRepositoryHashes.contains(repositoryHash)
    }

    /// Round 6i (H3-D184; spelling audit SP-R1): this snapshot with each of `roots` added to `agentWritableRoots` (at the
    /// end, in order) unless a root with the same bytes is already there; the recorded, exempt and host-run sets kept; the
    /// index rebuilt. A root that adds nothing (all already held) returns the snapshot unchanged. Empty strings are skipped.
    func addingFixedRoots(_ roots: [String]) -> HostGitTrustSnapshot {
        var merged = agentWritableRoots
        for root in roots where !root.isEmpty && !merged.contains(where: { HostPathBytes.same($0, root) }) {
            merged.append(root)
        }
        guard merged.count != agentWritableRoots.count else { return self }
        return HostGitTrustSnapshot(
            recordedCommonDirectories: recordedCommonDirectories, agentWritableRoots: merged,
            exemptCommonDirectories: exemptCommonDirectories, hostRunRepositoryHashes: hostRunRepositoryHashes,
            hostRunHolders: hostRunHolders)
    }

    /// Round 6h (W7): the same content byte for byte: the roots in the same order with the same bytes, and the two sets
    /// holding the same byte strings. Stricter than `==`, which takes two Unicode normal forms as equal, while
    /// `keepsRepositoryPrograms`, the recorded check and the cache keys built from the roots compare bytes. Two snapshots
    /// equal in this sense answer every question alike, so the owners' table may skip a write of one over the other.
    func hasSameBytes(as other: HostGitTrustSnapshot) -> Bool {
        guard agentWritableRoots.count == other.agentWritableRoots.count,
              recordedCommonDirectories.count == other.recordedCommonDirectories.count,
              exemptCommonDirectories.count == other.exemptCommonDirectories.count,
              zip(agentWritableRoots, other.agentWritableRoots).allSatisfy({ HostPathBytes.same($0, $1) })
        else { return false }
        func keys(_ paths: Set<String>) -> Set<HostPathBytes.PathKey> { Set(paths.map { HostPathBytes.PathKey($0) }) }
        // Round 6i: the host-run hashes too (ASCII hex), so a change of only that set is a write the owners' table lands.
        return keys(recordedCommonDirectories) == keys(other.recordedCommonDirectories)
            && keys(exemptCommonDirectories) == keys(other.exemptCommonDirectories)
            && hostRunRepositoryHashes == other.hostRunRepositoryHashes
            // Round 6j: and who holds them (ids), so that a write that changes only the holders is not skipped.
            && hostRunHolders == other.hostRunHolders
    }

    /// Round 6h (W7): this snapshot's roots (and their index, reused: no fold) with other common-directory sets (the
    /// owners' union, which filters its exempt set against these very roots first). Round 6i: `hostRunRepositoryHashes`
    /// nil keeps this snapshot's.
    func withCommonDirectories(
        recorded: Set<String>, exempt: Set<String>, hostRunRepositoryHashes: Set<String>? = nil,
        hostRunHolders: [String: Set<ProjectID>]? = nil
    ) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: recorded, agentWritableRoots: agentWritableRoots,
            exemptCommonDirectories: exempt, rootIndex: rootIndex,
            hostRunRepositoryHashes: hostRunRepositoryHashes ?? self.hostRunRepositoryHashes,
            hostRunHolders: hostRunHolders ?? self.hostRunHolders)
    }

    /// Resolves project paths with the bounded resolution of 3.5.1 step 3 (links followed only above an enclosing
    /// agent-writable root); a project with a link below one is left out of all three sets.
    static func make(projects: [Project], controlBase: String, sessionsRoot: String) -> HostGitTrustSnapshot {
        build(
            fixedRoots: baseRoots(controlBase: controlBase, sessionsRoot: sessionsRoot),
            priorRecorded: [], priorExempt: [], priorHostRun: [], priorHolders: [:], projects: projects)
    }

    /// The control base and the sessions root only: the state before the first publish. No exempt directories.
    static func initial(controlBase: String, sessionsRoot: String) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: [],
            agentWritableRoots: baseRoots(controlBase: controlBase, sessionsRoot: sessionsRoot),
            exemptCommonDirectories: [])
    }

    /// Recomputes all three sets over the union of the snapshot's projects and `projects`.
    /// The snapshot keeps only its three sets, so this recomputes from them: the old roots stay, the new projects' roots join
    /// them (one fixed point), each old recorded root is walked again against the merged roots, and the exempt set is the union
    /// less every directory a non-qualifying project has and every one whose root lies inside a merged root. It differs from
    /// `make` over the union in one case only: an old project first resolved through a link above every root, where a newly
    /// merged root now encloses that link, stays recorded under its resolved target. That is on the safe side: the target lies
    /// outside every root, so no container can write it, and a call made through the link path is refused by the location rule.
    /// A second difference, on the same side: every old root is passed as a fixed root, so a merge never removes one, and
    /// the fully resolved forms an earlier publish added (review 2, M2) stay even when the link that produced them is gone
    /// or points elsewhere now, where `make` over the union would list only the current targets.
    /// Round 6i (H3-D175): the host-run hashes are carried too: those of `projects` are decided afresh, every other one
    /// of the prior set is kept (a merge with one project never forgets the others).
    func merging(projects: [Project]) -> HostGitTrustSnapshot {
        Self.build(
            fixedRoots: agentWritableRoots,
            priorRecorded: recordedCommonDirectories, priorExempt: exemptCommonDirectories,
            priorHostRun: hostRunRepositoryHashes, priorHolders: hostRunHolders, projects: projects)
    }

    /// Whole components; `path` canonical.
    func isInsideAgentWritableRoot(_ path: String) -> Bool {
        // Both sides folded (review 2, S2): a spelling that differs from a root's only in letter case or Unicode normal
        // form names the same folder on a volume that ignores both, so it counts as inside. On a volume that does not
        // ignore case this can only answer "inside" more often, which refuses more.
        // Round 6h (W7): the same answer as `agentWritableRoots.contains { isInside(folded(path), root: folded($0)) }`, from
        // the index: one fold of `path`, then a lookup per component prefix, whatever the number of roots.
        rootIndex.contains(path)
    }

    /// True when `path` lies strictly inside an agent-writable root other than itself (section 3.8 step 4).
    func isNestedInAnotherRoot(_ path: String) -> Bool {
        // Folded on both sides, the "other than itself" test too: the snapshot lists a root in its walked spelling and in
        // the file system's spelling, and neither may count as another root enclosing the other.
        // Round 6h (W7): the index's strict lookup, the same answer as `agentWritableRoots.contains { folded($0) !=
        // folded(path) && isInside(folded(path), root: folded($0)) }`.
        rootIndex.containsStrictly(path)
    }

    /// Round 6h (W7): the outermost agent-writable root containing `path`, folded on both sides, whole components by bytes:
    /// of the roots `r` with `isInside(folded(path), root: folded(r))`, the one with the fewest bytes, the earliest in
    /// `agentWritableRoots` among equals; nil when none. The answer of the location resolver's `discover` loop
    /// (`roots.filter { … }.min { $0.utf8.count < $1.utf8.count }`), offered so that it can ask the index.
    func outermostAgentWritableRoot(containing path: String) -> String? {
        rootIndex.outermostRoot(containing: path)
    }

    /// `commonDirectory` is in `exemptCommonDirectories` byte for byte (section 3.6.6; round 6d, review 10 S2-7:
    /// `Set.contains` compares by canonical equivalence, so on a volume that keeps both Unicode normal forms the
    /// exemption applied to a byte-different folder; `isRecordedInTrust` already compared bytes).
    func keepsRepositoryPrograms(commonDirectory: String) -> Bool {
        exemptCommonDirectories.contains { HostPathBytes.same($0, commonDirectory) }
    }

    // MARK: Private: the bounded resolution of sections 3.2 and 3.5.1 step 3, and the exempt set of 3.6.6

    /// The control base and the sessions root (each is a mount root). Round 6i (H3-D184; SP-R1): internal (the two
    /// merges of `HostGitTrust` re-derive them on every merge, `addingFixedRoots`) and spelled `fullyResolved`: `realpath`
    /// when the folder exists, else the walk that follows every link in the part that exists and keeps the missing tail
    /// (never the lexical form alone, which kept `/var/...` for a base under a missing folder of `/private/var/...`).
    static func baseRoots(controlBase: String, sessionsRoot: String) -> [String] {
        HostGitTrustWalk.unique([
            HostGitTrustWalk.fullyResolved(controlBase), HostGitTrustWalk.fullyResolved(sessionsRoot),
        ])
    }

    /// `make` is this with no prior sets; `merging` passes its own sets.
    ///
    /// The roots are a superset of every host folder a container of a contributing project can mount read-write
    /// (review 2, M2): the bounded resolution of each project's root and worktree base, and in addition their fully
    /// resolved forms, which is what `GitWorktreeManager.canonical` hands the container spec and the VM shares at start.
    /// Every root, and every recorded common directory, is listed in the walked spelling and also in the spelling the file
    /// system gives (S2); every comparison against the roots in this file folds both sides (`HostGitTrustWalk.folded`).
    ///
    /// Round 6i (H3-D175), changed in round 6j (P3: the owner's rule is HOST-RUN WINS, in `make` and in `merging` alike,
    /// because the hash decides whether a text hands a git command to an agent): the host-run hashes are `priorHostRun`
    /// plus the hashes of the given projects that are host-run, less the hashes whose recorded holders (`priorHolders`:
    /// project ids) were ALL given again as not host-run (a project that turned its sandbox on) and that no given project
    /// holds now. A hash with no recorded holder stays; so does a hash another project, not given, still holds. `make` is
    /// this with no prior (every given project is decided in the one call, host-run wins).
    private static func build(
        fixedRoots: [String], priorRecorded: Set<String>, priorExempt: Set<String>, priorHostRun: Set<String>,
        priorHolders: [String: Set<ProjectID>], projects: [Project]
    ) -> HostGitTrustSnapshot {
        // Review 2, S3: a project contributes roots whenever it has a stored sandbox or is Nucleic Control, not only while
        // its sandbox is in effect, because a container started before the sandbox was switched off keeps its mounts until
        // it stops. This includes every project with `effectiveSandbox != nil` (which needs one of the two).
        let candidates = projects
            .filter { $0.sandbox != nil || $0.isNucleicControlled }
            .flatMap { [$0.rootPath, $0.resolvedWorktreeBase] }
        let bounded = rootsFixedPoint(fixed: fixedRoots, candidates: candidates)
        // Review 2, M2: the fully resolved form of each candidate, whatever the bounded resolution made of it (the same
        // path, a path it dropped because a link lies below another root, or a link target it never reached). A form
        // already inside a root adds nothing and is left out of the list.
        var walked = bounded
        for candidate in candidates {
            let mounted = HostGitTrustWalk.fullyResolved(candidate)
            if !HostGitTrustWalk.isInsideAny(mounted, roots: walked) { walked.append(mounted) }
        }
        let roots = HostGitTrustWalk.withFileSystemSpellings(walked)
        // Round 6h (W7): one index of the final roots, for every walk below, the exempt filter and the snapshot itself
        // (before, each walk and each filter step folded every root again).
        let index = HostGitTrustRootIndex(roots: roots)

        var recorded = Set<String>()
        var exemptCandidates = Set<String>()
        var disqualified = Set<String>()

        for old in priorRecorded {
            switch HostGitTrustWalk.resolve(rootOf(commonDirectory: old), index: index) {
            case .resolved(let root):
                for common in commonDirectories(ofRoot: root) {
                    recorded.insert(common)
                    if priorExempt.contains(old) {
                        exemptCandidates.insert(common)
                    } else {
                        disqualified.insert(common)
                    }
                }
            case .linkBelowRoot:
                logRootIsLink(commonDirectory: old)
            case .notDirectoryBelowRoot, .unresolvable:
                break
            }
        }

        // Round 6i (H3-D175): the hashes of every given project's common directory, in the recorded spellings and in the
        // fully resolved one (what the runner's canonical location hashes; it also covers a project the walk leaves out,
        // such as one nested below a link), split by whether the project's chats run on the Mac without a sandbox.
        var hostRunHere = Set<String>()
        var holdersHere: [String: Set<ProjectID>] = [:]
        for project in projects {
            var spellings = [commonDirectory(ofRoot: HostGitTrustWalk.fullyResolved(project.rootPath))]
            switch HostGitTrustWalk.resolve(project.rootPath, index: index) {
            case .resolved(let root):
                for common in commonDirectories(ofRoot: root) {
                    spellings.append(common)
                    recorded.insert(common)
                    // Section 3.6.6 (H3-D44, H3-D49): never sandboxed and not Nucleic Control.
                    if project.sandbox == nil && !project.isNucleicControlled {
                        exemptCandidates.insert(common)
                    } else {
                        disqualified.insert(common)
                    }
                }
            case .linkBelowRoot:
                logRootIsLink(commonDirectory: commonDirectory(ofRoot: HostGitTrustWalk.lexical(project.rootPath)))
            case .notDirectoryBelowRoot, .unresolvable:
                break
            }
            // Round 6k (H3-D215; RJ5-2): each spelling AND its firmlink twin (`/System/Volumes/Data/Users/u/R/.git` and
            // `/Users/u/R/.git`): git writes the short spelling into a linked worktree's `.git` file whatever spelling the
            // project was registered under (facts2 M-d), so the runner hashes that one in the project's chat worktrees.
            let hashes = spellings.flatMap { spelling -> [String] in
                [spelling] + (HostPathBytes.firmlinkTwin(spelling).map { [$0] } ?? [])
            }.map { HostGitNotices.repositoryHash(commonDirectory: $0) }
            if chatsRunOnHost(project) {
                hostRunHere.formUnion(hashes)
                for hash in hashes { holdersHere[hash, default: []].insert(project.id) }
            }
        }

        // Section 3.6.6: exempt only when no project recorded with the directory, in any spelling, disqualifies it, and its
        // root lies inside no root, the added fully resolved forms included. Both comparisons are folded (S2).
        let disqualifiedKeys = Set(disqualified.map(HostGitTrustWalk.folded))
        let exempt = exemptCandidates.filter { common in
            !disqualifiedKeys.contains(HostGitTrustWalk.folded(common))
                && !HostGitTrustWalk.isInsideAny(rootOf(commonDirectory: common), index: index)
        }
        // Round 6i (H3-D175), round 6j (P3): a merge with some projects decides only theirs, by id; host-run wins. Each given
        // project leaves every prior holder set (it is decided afresh above, and re-enters where it is host-run). A prior
        // hash whose holders were recorded and are all gone leaves; one without recorded holders, or still held by a project
        // that was not given, stays.
        let given = Set(projects.map(\.id))
        var holders: [String: Set<ProjectID>] = [:]
        var leaving = Set<String>()
        for (hash, ids) in priorHolders {
            let remaining = ids.subtracting(given)
            if remaining.isEmpty { leaving.insert(hash) } else { holders[hash] = remaining }
        }
        for (hash, ids) in holdersHere { holders[hash, default: []].formUnion(ids) }
        let hostRun = priorHostRun.union(hostRunHere).filter { !leaving.contains($0) || holders[$0] != nil }
        return HostGitTrustSnapshot(
            recordedCommonDirectories: recorded, agentWritableRoots: roots, exemptCommonDirectories: exempt,
            rootIndex: index, hostRunRepositoryHashes: hostRun, hostRunHolders: holders)
    }

    /// Round 6i (H3-D175): the project's chats run on the Mac without a sandbox: not Nucleic Control (always sandboxed)
    /// and no enabled stored sandbox (`sandboxed: project.sandbox?.enabled == true` is what the chat start reads).
    static func chatsRunOnHost(_ project: Project) -> Bool {
        !project.isNucleicControlled && project.sandbox?.enabled != true
    }

    /// `<root>/.git`, and the same in the spelling the file system gives `root` when that differs only in letter case or
    /// Unicode normal form (review 2, S2).
    private static func commonDirectories(ofRoot root: String) -> [String] {
        var result = [commonDirectory(ofRoot: root)]
        if let spelled = HostGitTrustWalk.fileSystemSpelling(root) { result.append(commonDirectory(ofRoot: spelled)) }
        return result
    }

    /// The fixed roots, then every candidate resolved against the roots found so far, until the list settles. A candidate
    /// that resolves to nothing (a link or a non-directory below a root) is left out.
    private static func rootsFixedPoint(fixed: [String], candidates: [String]) -> [String] {
        var previous: [String] = []
        var resolved: [String] = []
        for _ in 0...(candidates.count + 1) {
            let current = HostGitTrustWalk.unique(fixed + resolved)
            // Round 6h (W7): built afresh in every pass from that pass's roots (an index kept from an earlier pass would
            // miss the roots this pass added and change the answers).
            let index = HostGitTrustRootIndex(roots: current)
            let next = HostGitTrustWalk.unique(candidates.compactMap { candidate -> String? in
                if case .resolved(let path) = HostGitTrustWalk.resolve(candidate, index: index) { return path }
                return nil
            })
            if next == resolved { return current }
            previous = resolved
            resolved = next
        }
        // Did not settle: keep every root either of the last two passes found (more roots refuse more).
        return HostGitTrustWalk.unique(fixed + previous + resolved)
    }

    private static func commonDirectory(ofRoot root: String) -> String {
        root == "/" ? "/.git" : root + "/.git"
    }

    private static func rootOf(commonDirectory: String) -> String {
        guard commonDirectory.hasSuffix("/.git") else { return commonDirectory }
        let root = String(commonDirectory.dropLast("/.git".count))
        return root.isEmpty ? "/" : root
    }

    /// LOG2 (section 3.13): the snapshot left a project out because a link lies below an enclosing root. The hash is over the
    /// lexical common directory, because such a project has no canonical one.
    private static func logRootIsLink(commonDirectory: String) {
        let hash = HostGitNotices.repositoryHash(commonDirectory: commonDirectory)
        HostGitNotices.log(
            "hostgit.location.refused repo=\(hash) verb=snapshot reason=root-is-link",
            dedupeKey: "\(hash)|root-is-link")
    }
}

/// Round 6h (W7, `.orchestra-notes/h3-6h-perf-probe.md`): a list of agent-writable roots, each folded once
/// (`HostGitTrustWalk.folded`, the fold every check against the roots used), kept as byte keys. Immutable: built in an
/// initialiser and never changed. A question folds the path once and looks up its component prefixes, so its cost
/// depends on the depth of the path, not on the number of roots.
///
/// The answers are exactly those of the loop it replaces, `roots.contains { HostPathBytes.isInside(folded(path), root:
/// folded($0)) }`: for a folded root `r` other than the single byte `/`, `isInside(k, root: r)` holds exactly when `k`
/// equals `r` byte for byte, or `k[0..<i]` equals `r` for some `i` with `k[i] == 0x2F`; and a root `/` holds every `k` that
/// starts with 0x2F. So: a root `/a/b` holds `/a/b` and `/a/b/c`, never `/a/bc`; a root with a trailing `/` holds itself and
/// what lies below a doubled slash; an empty root (folded `""`) holds `""` and every absolute path; nothing else.
struct HostGitTrustRootIndex: Sendable {
    /// The roots as given, in their order (for `outermostRoot`).
    private let roots: [String]
    /// Every root's folded key, with the positions in `roots` of the roots that fold to it.
    private let positions: [HostPathBytes.PathKey: [Int]]
    /// The byte lengths of those keys: a prefix of any other length is no key and is not looked up.
    private let keyLengths: Set<Int>
    /// The positions of the roots whose folded key is the single byte `/`.
    private let slashRoots: [Int]
    /// Round 6j (H3-D208; S6i-2): the short names (`/<firmlinked entry>`, folded) a root above the firmlink point also
    /// holds, with the positions of those roots (`HostPathBytes.firmlinkAliases(ofRootKey:)`). A root that holds
    /// `/system/volumes/data/users/…` holds `/users/…`, the key `containmentKey` gives that same folder. An asked key equal
    /// to an alias is strictly inside its root (the root's own key is another one).
    private let aliasPositions: [HostPathBytes.PathKey: [Int]]
    /// The byte lengths of the alias keys.
    private let aliasLengths: Set<Int>
    /// Round 6h (wiring-C): the roots sorted by their UTF-8 bytes and joined by NUL, built once here: the key the scoped
    /// user listing's cache (`HostGitReadRepository.userScopeListing`) compares, byte for byte the value it computed on
    /// every call before. Roots with equal bytes are the same string, so the order among them changes no byte.
    let rootsKey: String

    /// One fold per root.
    init(roots: [String]) {
        var positions: [HostPathBytes.PathKey: [Int]] = [:]
        var keyLengths = Set<Int>()
        var slashRoots: [Int] = []
        var aliasPositions: [HostPathBytes.PathKey: [Int]] = [:]
        var aliasLengths = Set<Int>()
        for (position, root) in roots.enumerated() {
            let key = Self.key(root)
            if key == [HostPathBytes.slash] { slashRoots.append(position) }
            positions[HostPathBytes.PathKey(bytes: key), default: []].append(position)
            keyLengths.insert(key.count)
            for alias in HostPathBytes.firmlinkAliases(ofRootKey: key) {
                aliasPositions[HostPathBytes.PathKey(bytes: alias), default: []].append(position)
                aliasLengths.insert(alias.count)
            }
        }
        self.roots = roots
        self.positions = positions
        self.keyLengths = keyLengths
        self.slashRoots = slashRoots
        self.aliasPositions = aliasPositions
        self.aliasLengths = aliasLengths
        self.rootsKey = roots.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            .joined(separator: "\u{0}")
    }

    /// `path` is a root or lies below one (folded on both sides, whole components by bytes). One fold.
    func contains(_ path: String) -> Bool {
        contains(key: Self.key(path), strictly: false)
    }

    /// `path` lies inside a root whose folded key differs from `path`'s (a root equal to `path` in folded bytes does not
    /// count, in any spelling). One fold.
    func containsStrictly(_ path: String) -> Bool {
        contains(key: Self.key(path), strictly: true)
    }

    /// Of the roots that hold `path`, the one that holds the shortest folded prefix of it; on a tie, a root that holds the
    /// path through a firmlink alias (it lies above the firmlink point and is the outer folder, round 6k, RJ5-9), then the
    /// one with the fewest bytes, the earliest among equals; nil when none. One fold.
    func outermostRoot(containing path: String) -> String? {
        let key = Self.key(path)
        // Each match is a root's position, the length of the folded prefix of `path` it holds (a root's own key length,
        // or, for a root above the firmlink point, the length of the short name it holds the path through), and whether it
        // holds the path through such a short name (round 6k, RJ5-9).
        var matched: [(position: Int, length: Int, viaAlias: Bool)] = []
        if key.first == HostPathBytes.slash {
            matched.append(contentsOf: slashRoots.map { (position: $0, length: 1, viaAlias: false) })
        }
        for end in key.indices where key[end] == HostPathBytes.slash && keyLengths.contains(end) {
            if let found = positions[HostPathBytes.PathKey(bytes: Array(key[..<end]))] {
                matched.append(contentsOf: found.map { (position: $0, length: end, viaAlias: false) })
            }
        }
        if keyLengths.contains(key.count), let found = positions[HostPathBytes.PathKey(bytes: key)] {
            matched.append(contentsOf: found.map { (position: $0, length: key.count, viaAlias: false) })
        }
        // Round 6j (H3-D208): the roots that hold the path through the short names of the firmlinks.
        for end in key.indices where key[end] == HostPathBytes.slash && aliasLengths.contains(end) {
            if let found = aliasPositions[HostPathBytes.PathKey(bytes: Array(key[..<end]))] {
                matched.append(contentsOf: found.map { (position: $0, length: end, viaAlias: true) })
            }
        }
        if aliasLengths.contains(key.count), let found = aliasPositions[HostPathBytes.PathKey(bytes: key)] {
            matched.append(contentsOf: found.map { (position: $0, length: key.count, viaAlias: true) })
        }
        // A root `/` can be found twice (by the rule above and as a prefix of `//`); the same position twice changes no
        // minimum. Round 6j (S6i-7): the root that holds the SHORTEST FOLDED PREFIX of `path`, not the one whose spelling has
        // the fewest bytes: the fold equates a root spelled `/System/Volumes/Data/Users/u` (20 bytes longer) with
        // `/Users/u`, and an inner root must not win over the outer one by the length of the outer one's spelling.
        let best = matched.min { left, right in
            if left.length != right.length { return left.length < right.length }
            // Round 6k (RJ5-9): on an equal prefix, a root that holds the path through a firmlink alias lies above the
            // firmlink point and is the outer folder (`/System/Volumes/Data` holds `/Users`, not the reverse).
            if left.viaAlias != right.viaAlias { return left.viaAlias }
            // The same prefix: as before round 6j, the fewest bytes of the spelling, then the earliest.
            let leftCount = roots[left.position].utf8.count
            let rightCount = roots[right.position].utf8.count
            return leftCount != rightCount ? leftCount < rightCount : left.position < right.position
        }
        return best.map { roots[$0.position] }
    }

    private func contains(key: [UInt8], strictly: Bool) -> Bool {
        // A root `/` holds every path that starts with 0x2F; strictly, every one but `/` itself.
        if !slashRoots.isEmpty, key.first == HostPathBytes.slash, !(strictly && key == [HostPathBytes.slash]) {
            return true
        }
        // A root that is `key` cut just before one of its 0x2F bytes (`i == 0` is the empty root): never equal to `key`.
        for end in key.indices where key[end] == HostPathBytes.slash && keyLengths.contains(end) {
            if positions[HostPathBytes.PathKey(bytes: Array(key[..<end]))] != nil { return true }
        }
        // Round 6j (H3-D208): a root above the firmlink point also holds the short names of the firmlinked folders below it:
        // an alias that is `key` cut before a 0x2F, or `key` itself, is inside (strictly: the root's own key is another).
        for end in key.indices where key[end] == HostPathBytes.slash && aliasLengths.contains(end) {
            if aliasPositions[HostPathBytes.PathKey(bytes: Array(key[..<end]))] != nil { return true }
        }
        if aliasLengths.contains(key.count), aliasPositions[HostPathBytes.PathKey(bytes: key)] != nil { return true }
        // A root equal to `key`: inside, but not strictly inside.
        guard !strictly, keyLengths.contains(key.count) else { return false }
        return positions[HostPathBytes.PathKey(bytes: key)] != nil
    }

    /// The folded bytes every comparison uses: `HostGitTrustWalk.folded`, as the loop this replaces folded both sides.
    private static func key(_ path: String) -> [UInt8] {
        Array(HostGitTrustWalk.folded(path).utf8)
    }

    #if DEBUG
    /// Tests only (round 6h, W7): when set for a task, every `HostGitTrustWalk.folded` call made in that task (by the
    /// index, the walk, or a loop over the roots) adds one. Task-local, so parallel tests never see each other's folds.
    @TaskLocal static var testFoldCounter: TestFoldCounter?

    /// Tests only (round 6k, CA6j-10): `HostGitTrustWalk.isInsideAny(_:roots:)`, the loop over the roots `build` asks for
    /// each fully resolved form (the walk is private to this file).
    static func testIsInsideAny(_ path: String, roots: [String]) -> Bool {
        HostGitTrustWalk.isInsideAny(path, roots: roots)
    }

    /// A count shared by the tasks that bind it.
    final class TestFoldCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        init() {}

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func add() {
            lock.lock()
            count += 1
            lock.unlock()
        }
    }
    #endif
}

/// Part A's path walk (sections 3.2 and 3.5.1 step 3): links are followed only while the prefix built so far lies outside
/// every agent-writable root; at or below a root every further component must be a real directory.
private enum HostGitTrustWalk {
    enum Outcome: Equatable {
        case resolved(String)
        /// A link (or an unreadable link) below an enclosing root: LOG2 `root-is-link`.
        case linkBelowRoot
        /// A missing entry or a non-directory below an enclosing root.
        case notDirectoryBelowRoot
        /// More than 32 links, an empty link, or an unreadable link outside every root.
        case unresolvable
    }

    private enum Entry {
        case directory
        case link(String)
        case unreadableLink
        case other
        case missing
    }

    private static let maxLinks = 32

    static func resolve(_ path: String, roots: [String]) -> Outcome {
        // Round 6h (W7): one index of `roots` (one fold per root, as `foldedRoots` was), then the walk below.
        resolve(path, index: HostGitTrustRootIndex(roots: roots))
    }

    /// `resolve(_:roots:)` against the roots `index` was built from: "below a root" is `index.contains(prefix)`, which
    /// answers exactly `roots.map(folded).contains { isInside(folded(prefix), root: $0) }` (round 6h, W7).
    static func resolve(_ path: String, index: HostGitTrustRootIndex) -> Outcome {
        // Round 6d (review 10 S2-5, S2-2): every component a byte component (`HostPathBytes`), so a root whose name ends
        // in a prepended mark and the name below it stay two components and a link directly below the root is checked.
        // A path `HostPathBytes.lexical` refuses (a `..` above `/`, a NUL) is `unresolvable`, as an unreadable link is:
        // the project is then neither recorded nor exempt, and its root is still added in its fully resolved (or lexical)
        // form by `build`, so the answer errs towards "agent-writable".
        let absolute = path.utf8.first == HostPathBytes.slash
            ? path : FileManager.default.currentDirectoryPath + "/" + path
        guard let start = HostPathBytes.lexicalComponents(absolute) else { return .unresolvable }
        var built: [String] = []
        var pending = Array(start.reversed())
        var links = 0
        // Folded on both sides (review 2, S2; round 6d: a default APFS volume's fold, `apfsFoldKey`, compared by bytes):
        // the prefix keeps the spelling of the recorded path and of the link targets, which may differ from a root's in
        // letter case or normal form alone; such a prefix lies below that root on a volume that ignores both, so links
        // there must not be followed. On a volume that does not, a link is refused more often (fail closed).
        // Round 6h (W7): the roots are folded once, in `index`; the prefix once per component, in `index.contains`.
        while let component = pending.popLast() {
            if HostPathBytes.same(component, ".") || component.isEmpty { continue }
            if HostPathBytes.same(component, "..") {
                if !built.isEmpty { built.removeLast() }
                continue
            }
            let belowRoot = index.contains(Self.path(built))
            switch entry(at: Self.path(built + [component])) {
            case .directory:
                built.append(component)
            case .link(let target):
                if belowRoot { return .linkBelowRoot }
                links += 1
                guard links <= maxLinks, !target.isEmpty, !HostPathBytes.containsNUL(target) else { return .unresolvable }
                if target.utf8.first == HostPathBytes.slash { built.removeAll() }
                let parts = HostPathBytes.components(target, omittingEmpty: true)
                pending.append(contentsOf: parts.reversed())
            case .unreadableLink:
                return belowRoot ? .linkBelowRoot : .unresolvable
            case .other, .missing:
                if belowRoot { return .notDirectoryBelowRoot }
                built.append(component)
            }
        }
        return .resolved(Self.path(built))
    }

    /// `path` made absolute and standardised lexically: no `.`, `..` or empty components, cut at the byte 0x2F (round
    /// 6d). A `..` at `/` stays at `/`, as the kernel takes it (this feeds the lexical fallbacks, which must name the
    /// folder a process would reach; `resolve` refuses such a path itself, `unresolvable`).
    static func components(ofAbsolute path: String) -> [String] {
        let absolute = path.utf8.first == HostPathBytes.slash
            ? path : FileManager.default.currentDirectoryPath + "/" + path
        var result: [String] = []
        for part in HostPathBytes.components(absolute, omittingEmpty: true) {
            if HostPathBytes.same(part, ".") { continue }
            if HostPathBytes.same(part, "..") {
                if !result.isEmpty { result.removeLast() }
                continue
            }
            result.append(part)
        }
        return result
    }

    static func path(_ components: [String]) -> String {
        "/" + components.joined(separator: "/")
    }

    static func lexical(_ path: String) -> String {
        Self.path(components(ofAbsolute: path))
    }

    /// Whole components by bytes (round 6d, review 10 S1-2: `hasPrefix(root + "/")` compared clusters, so
    /// `<root>/\u{36F}evil` read as outside the root): `path` is `root` or lies below it (`HostPathBytes.isInside`).
    static func isInside(_ path: String, root: String) -> Bool {
        HostPathBytes.isInside(path, root: root)
    }

    /// Deduplicated by bytes (round 6d: a `Set<String>` merged two roots that are each other's other normal form).
    static func unique(_ paths: [String]) -> [String] {
        var seen = Set<HostPathBytes.PathKey>()
        return paths.filter { seen.insert(HostPathBytes.PathKey($0)).inserted }
    }

    /// The form every comparison against the roots uses on both sides (review 2, S2). Round 6d: a default APFS volume's
    /// fold (`HostPathBytes.apfsFoldKey`: canonical decomposition, then lower case with `ſ` as `s`, which `lowercased()`
    /// missed), returned as a string only so that `isInside` can compare it by bytes. APFS and HFS+ in their default,
    /// case-insensitive form name one folder by every spelling that folds alike; for a few letters outside ASCII (final
    /// sigma, Cherokee) Unicode's lower case differs from APFS's fold, which can merge or split a rare spelling.
    static func folded(_ path: String) -> String {
        #if DEBUG
        HostGitTrustRootIndex.testFoldCounter?.add()   // round 6h (W7): tests count folds, per task
        #endif
        // Round 6i (H3-D177; SP-F1): the containment key, which also rewrites a leading `/System/Volumes/Data/<firmlinked
        // entry>` to `/<entry>`, so both names of one folder fold alike on both sides of every containment question.
        return HostPathBytes.containmentKey(path).string ?? path
    }

    /// Whole components, folded on both sides: `path` is a root of `roots` or lies below one.
    static func isInsideAny(_ path: String, roots: [String]) -> Bool {
        let key = folded(path)
        return roots.contains { root in
            let rootKey = folded(root)
            if isInside(key, root: rootKey) { return true }
            // Round 6j (H3-D208; S6i-2): a root above the firmlink point also holds the short names of the folders below it.
            return HostPathBytes.firmlinkAliases(ofRootKey: Array(rootKey.utf8)).contains { alias in
                isInside(key, root: String(decoding: alias, as: UTF8.self))
            }
        }
    }

    /// `isInsideAny(_:roots:)` against the roots `index` was built from (round 6h, W7): one fold of `path`.
    static func isInsideAny(_ path: String, index: HostGitTrustRootIndex) -> Bool {
        index.contains(path)
    }

    /// What a container is given as the mount source for `path` (review 2, M2), in the snapshot's form. The container spec
    /// and the VM shares mount `GitWorktreeManager.canonical(path)`, which follows every link; this is `realpath` (every
    /// link followed, each name as the file system gives it, `/private` kept on macOS) when the path resolves; else the walk
    /// with no roots, which follows every link in the part that exists and keeps a missing tail as written, as
    /// `resolvingSymlinksInPath` does; else (a loop of links, an unreadable link) the lexical form.
    static func fullyResolved(_ path: String) -> String {
        if let resolved = resolvedRealPath(path) { return resolved }
        if case .resolved(let walked) = resolve(path, roots: []) { return walked }
        return lexical(path)
    }

    /// The spelling the file system gives `path`, when it differs from `path` in letter case (or Unicode normal form) only;
    /// nil otherwise. Darwin's `realpath(3)` replaces each component it walks with the name `getattrlist(ATTR_CMN_NAME)`
    /// returns, which is the name as stored on disk (Libc `stdlib/FreeBSD/realpath.c`: "replace with the real name
    /// (matters on case-insensitive filesystems)"); on a volume without `getattrlist` it keeps the given name. A result
    /// that differs in more than spelling means `realpath` went through a link that appeared after the walk: then nil, and
    /// the walked form alone stands.
    static func fileSystemSpelling(_ path: String) -> String? {
        // By bytes (round 6d): a result in the other normal form is another spelling, and the folds compared as bytes.
        guard let resolved = resolvedRealPath(path), !HostPathBytes.same(resolved, path),
              HostPathBytes.same(folded(resolved), folded(path))
        else { return nil }
        return resolved
    }

    /// `paths`, each followed by its file-system spelling when that differs (review 2, S2). Nothing is removed.
    static func withFileSystemSpellings(_ paths: [String]) -> [String] {
        unique(paths.flatMap { path -> [String] in
            guard let spelled = fileSystemSpelling(path) else { return [path] }
            return [path, spelled]
        })
    }

    /// `realpath`, or the lexical form when the path does not resolve (a missing folder).
    static func realPath(_ path: String) -> String {
        #if os(Windows)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        return resolvedRealPath(path) ?? lexical(path)
        #endif
    }

    /// `realpath`; nil when the path does not resolve.
    private static func resolvedRealPath(_ path: String) -> String? {
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        // Not valid UTF-8: nil (round 6d), never a replacement character naming another folder.
        return HostPathBytes.validUTF8(UnsafeBufferPointer(start: resolved, count: strlen(resolved)).map {
            UInt8(bitPattern: $0)
        })
        #endif
    }

    private static func entry(at path: String) -> Entry {
        #if os(Windows)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return .missing }
        let type = attributes[.type] as? FileAttributeType
        if type == .typeSymbolicLink {
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return .unreadableLink }
            return .link(target)
        }
        return type == .typeDirectory ? .directory : .other
        #else
        var info = stat()
        guard lstat(path, &info) == 0 else {
            return (errno == ENOENT || errno == ENOTDIR) ? .missing : .other
        }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            return .directory
        case S_IFLNK:
            var buffer = [CChar](repeating: 0, count: 4097)
            let count = readlink(path, &buffer, 4096)
            guard count >= 0 else { return .unreadableLink }
            let bytes = buffer[0..<count].map { UInt8(bitPattern: $0) }
            // A target that is not valid UTF-8 is an unreadable link (round 6d), never a U+FFFD spelling.
            guard let target = HostPathBytes.validUTF8(bytes) else { return .unreadableLink }
            return .link(target)
        default:
            return .other
        }
        #endif
    }
}

/// Where host git looks (section 3.5). Paths canonical.
struct HostGitLocation: Sendable, Equatable {
    let workTree: String?          // nil for a bare repository
    let gitDirectory: String       // the admin directory T, or C for a main checkout
    let commonDirectory: String    // C
    let isLinkedWorktree: Bool
}

/// Why a location was refused (section 3.5).
enum HostGitLocationRefusal: String, Error, Sendable, Equatable, CaseIterable {
    case pointerMismatch = "the worktree's git pointer does not name the project's own git folder"
    case gitEntryNotRegular = "the worktree's .git is neither a regular file nor a folder"
    case noRepository = "no repository was found where one is expected"
    case unsupportedLayout = "the project folder is a linked worktree or a submodule checkout"
    /// Section 3.5.1 step 5a: a child of the common directory is a link or of the wrong kind, or a ref or log path is one
    /// git does not write. Round 6d: no longer the case for a shared object store or for the entry bounds (their own
    /// cases below); the raw value is kept because code and tests match on it.
    case linkBelowRoot = "the repository's git folder holds a link, a shared object store, or an unexpected file"
    /// Round 6d (honest-use review T1, H2-4): `objects/info/alternates` names another object store (M23).
    case sharedObjectStore = "the repository borrows its objects from another repository"
    /// Round 6d (T1): the ref and reflog walk met more than `refEntryLimit` entries (M24).
    case tooManyRefs = "the repository holds more loose refs and reflog files than Nucleic checks"
    /// Round 6d (T1, delta review 6 R6-9): `objects/pack` holds more than `packFolderEntryLimit` entries (M25).
    case tooManyPacks = "the repository's pack folder holds more files than Nucleic checks"
    /// Round 6d (honest-use review section 7 rule 1, delta review 6 R6-1): a reftable repository inside an
    /// agent-writable root, refused in this version (M15).
    case reftable = "the repository stores its refs in the reftable format"
    /// Round 6d (section 7 rule 5, delta review 6 R6-3): the checked-out branch is a symbolic ref to another branch, an
    /// alias such as `master` for `main` (M21).
    case symbolicBranch = "the checked-out branch is an alias of another branch"
    /// Round 6d (T2, H2-1): the work tree's `.git` is a file that points at a git directory that is not
    /// `<C>/worktrees/<name>` (a separate git directory, or a submodule's directory), inside an agent-writable root (M22).
    /// Before this round it was `pointerMismatch`, whose text recommended `git worktree repair`, which is wrong here.
    case separateGitDirectory = "the project's .git is a file that points at a git folder somewhere else"
    /// Round 6e (review A2, A2-4c): the walk of `<C>/lfs` before a call that can start git-lfs met more than
    /// `lfsStoreEntryLimit` entries (M34: `git lfs prune`). Before, this was `linkBelowRoot`, whose text (a link or a
    /// file git doesn't write) was untrue for it.
    case lfsStoreTooLarge = "the repository's Git LFS store holds more files than Nucleic checks"
    /// Round 6f (review RA, S3-2): a file the checks before a git call must read could not be read (permissions, I/O, over
    /// the bound), as opposed to a link or a file of the wrong kind (M37).
    case unreadableState = "a file in the repository's git folder could not be read"
    /// Round 6g (H3-D133 revised; review RA, RA6f-5): a read without the profile inside an agent-writable root (an inert
    /// located call) did not answer within `GitRunner.unprofiledReadTimeout` and was killed (M38).
    case readTimedOut = "a git read in the repository didn't answer in time"

    /// The ref and reflog entries the resolver's walk visits at most (`ResolverRefs.maxEntries`; the two must stay equal,
    /// the text quotes this one).
    static let refEntryLimit = 50_000
    /// The entries below `<C>/lfs` the walk visits at most (`HostGitLFS.storageEntryLimit` is this one; the text quotes
    /// it). About 142,000 LFS objects reach it (one file each, plus up to 65,792 fan-out folders).
    static let lfsStoreEntryLimit = 200_000
    /// The entries of `<C>/objects/pack` the resolver reads at most (`ResolverNames.maxPackEntries`; the two must stay
    /// equal, the text quotes this one).
    static let packFolderEntryLimit = 10_000

    /// The notice's `detail` and LOG2's `reason=` for this refusal. The five older codes are the ones
    /// `HostGitRunnerLog.code` and `HostGitProfile`'s `logCode` give today.
    var detailCode: String {
        switch self {
        case .pointerMismatch: return "pointer-mismatch"
        case .gitEntryNotRegular: return "git-entry-not-regular"
        case .noRepository: return "no-repository"
        case .unsupportedLayout: return "unsupported-layout"
        case .linkBelowRoot: return "link-below-root"
        case .sharedObjectStore: return "shared-object-store"
        case .tooManyRefs: return "too-many-refs"
        case .tooManyPacks: return "too-many-packs"
        case .reftable: return "reftable"
        case .symbolicBranch: return "symbolic-branch"
        case .separateGitDirectory: return "separate-git-dir"
        case .lfsStoreTooLarge: return "lfs-store-too-large"
        case .unreadableState: return "unreadable-state"
        case .readTimedOut: return "read-timed-out"
        }
    }

    /// The refusal whose `detailCode` is `code`; nil for a code this build does not know.
    init?(detailCode code: String) {
        guard let match = Self.allCases.first(where: { $0.detailCode == code }) else { return nil }
        self = match
    }

    /// The notice kind a poster uses for this refusal: none for `noRepository` (it has no message), `unsupportedLayout`
    /// (M8) for that case, `locationRefused` (M3 and its variants, with `detailCode` as the detail) for every other.
    var noticeKind: HostGitNotice.Kind? {
        switch self {
        case .noRepository: return nil
        case .unsupportedLayout: return .unsupportedLayout
        case .pointerMismatch, .gitEntryNotRegular, .linkBelowRoot, .sharedObjectStore, .tooManyRefs, .tooManyPacks,
             .reftable, .symbolicBranch, .separateGitDirectory, .lfsStoreTooLarge, .unreadableState, .readTimedOut:
            return .locationRefused
        }
    }

    /// The text of this refusal with `subject` naming the repository: "this repository" in `HostGitRefusal.description`,
    /// “<display name>” in the banner (`HostGitNoticeTexts.location`). No path, hash or value; `subject` never starts a
    /// sentence. The plan's number is in each comment.
    ///
    /// Round 6i (H3-D175): `repositoryHash` (defaulted, last) decides the agent route of the arms that give the chat's
    /// agent a command (M3, M15, M21, M23, M24, M25, M34): each is built as `first` (what Nucleic did not do, and why)
    /// and the rest, and returned through `HostGitRefusal.withAgentRoute`, which withholds the route for a repository
    /// whose project's chats run on the Mac without a sandbox. Nil keeps the whole text. The sentence after every
    /// command is `HostGitRefusal.agentSandboxReason` (M67).
    func text(subject: String, repositoryHash: String? = nil) -> String {
        let lead = HostGitRefusal.agentCommandLead
        let reason = " " + HostGitRefusal.agentSandboxReason
        func routed(_ first: String, _ rest: String) -> String {
            HostGitRefusal.withAgentRoute(first + " " + rest, whatHappened: first, repositoryHash: repositoryHash)
        }
        switch self {
        case .pointerMismatch:
            // M3 (round 6h, H3-D159: the command is for the chat's agent, in its sandbox). Round 6i (T6h-8, T6h-14): run in
            // the project's own folder (the main checkout, mounted in every chat's container), which repairs each linked
            // worktree's pointer; the old "Otherwise check the worktree's `.git` file." is gone (no safe means).
            return routed(
                "Nucleic stopped running git in \(subject): \(rawValue), so its git settings could come from somewhere "
                    + "else.",
                "If you moved the project's folder yourself, or the chat's `.git` file was changed, ask the agent of one "
                    + "of this project's chats, working in the project's own folder, \(lead)`git worktree repair`."
                    + "\(reason) If you moved or renamed the chat's own folder, move it back where it was: that repair "
                    + "doesn't find a chat folder that moved.")
        case .gitEntryNotRegular:
            // M3, corrected in round 6d: `git worktree repair` does not replace a `.git` of the wrong kind. Round 6i
            // (T6h-8): "check what put it there" had no safe means; the agent is asked.
            return "Nucleic stopped running git in \(subject): \(rawValue), so its git settings could come from somewhere "
                + "else. If you made it yourself, replace it with the `.git` file or folder git made; otherwise ask the "
                + "agent of one of this project's chats what put it there."
        case .linkBelowRoot:
            // M3's variant, narrowed in round 6d (T1, R6-4) to the causes that remain here. Round 6i (T6h-8): as above.
            return "Nucleic stopped running git in \(subject): its git folder holds a link, or a file of a kind or "
                + "name git doesn't write there, which Nucleic doesn't accept in a repository agents can change. Nucleic "
                + "runs no git there until it is removed: if you made it yourself, replace it with a real folder or "
                + "file; otherwise ask the agent of one of this project's chats what put it there."
        case .sharedObjectStore:
            // M23 (T1; round 6h, H3-D159: a fresh clone, or the agent's route). Round 6i (T6h-3): the deletion only after a
            // repack that succeeded.
            return routed(
                "Nucleic stopped running git in \(subject): it borrows its objects from another repository (a shared "
                    + "object store, for example after a clone with `--shared` or `--reference`), which Nucleic doesn't "
                    + "accept in a repository agents can change.",
                "If you made it that way yourself, add a fresh clone made without those options as the project instead. "
                    + "Or ask the agent of one of this project's chats \(lead)`git repack -a -d`, and then, only if that "
                    + "succeeded, to delete the `alternates` file in the `info` folder of the `objects` folder inside "
                    + "`.git`; this works only when the other repository lies inside the project.\(reason) Then try again.")
        case .tooManyRefs:
            // M24 (T1; round 6h, H3-D159: the agent's route).
            return routed(
                "Nucleic didn't run git in \(subject): it has more loose refs and reflog files than Nucleic checks "
                    + "before updating refs (\(Self.grouped(Self.refEntryLimit)) in all).",
                "Ask the agent of one of this project's chats \(lead)`git pack-refs --all`. If that is not enough, ask it "
                    + "also to expire old reflog entries, which shortens how far back the reflog can undo changes."
                    + "\(reason) Then try again.")
        case .tooManyPacks:
            // M25 (T1, R6-9; round 6h, H3-D159: the agent's route).
            return routed(
                "Nucleic didn't run git in \(subject): its pack folder holds more files than Nucleic checks "
                    + "(\(Self.grouped(Self.packFolderEntryLimit))).",
                "Ask the agent of one of this project's chats \(lead)`git repack -a -d`, which combines the packs."
                    + "\(reason) Then try again.")
        case .reftable:
            // M15 (section 7 rule 1; round 6h, H3-D159: the agent's route, the version note for the sandbox's git).
            return routed(
                "Nucleic doesn't run git in \(subject) yet: it stores its refs in the reftable format, which this "
                    + "version of Nucleic doesn't support in a repository agents can change.",
                "To use it with Nucleic now, ask the agent of one of this project's chats \(lead)`git refs migrate "
                    + "--ref-format=files` (it needs git 2.46 or newer there).\(reason) Support for reftable will return "
                    + "in a later version.")
        case .symbolicBranch:
            // M21 (section 7 rule 5; round 6h, H3-D159: the agent's route).
            return routed(
                "Nucleic didn't run git in \(subject): the checked-out branch is an alias of another branch (a "
                    + "symbolic ref, for example `master` pointing at `main`), which Nucleic doesn't follow in a repository "
                    + "agents can change.",
                "Ask the agent of one of this project's chats \(lead)`git symbolic-ref HEAD refs/heads/`, followed by "
                    + "the name of the branch the alias names; that changes no file.\(reason) Then try again.")
        case .separateGitDirectory:
            // M22 (T2; round 6h, review Z6g-12: no folder is named or moved; the refusal carries no path).
            return "Nucleic doesn't run git in \(subject): its `.git` is a file that points at a git folder somewhere "
                + "else (a separate git directory, or a submodule of another repository). In a project agents can "
                + "change, Nucleic only runs git where `.git` is the project's own folder, and agents can rewrite that "
                + "file to point at any folder. If you set the project up this way yourself, add the repository that "
                + "owns that git folder as the project instead. If you didn't, don't move or add the folder the file "
                + "names: it may not belong to this project; ask the agent of one of this project's chats to put the "
                + "project's own git folder back."
        case .unsupportedLayout:
            // M8, corrected in round 6d (T3): shown for every project with a stored sandbox, also a switched-off one.
            return "Nucleic didn't run git in \(subject): the project folder is a linked worktree or a submodule "
                + "checkout, or lies inside another repository, and Nucleic treats it as a folder agents can change "
                + "(its sandbox is on, or its settings were once saved with a sandbox setting). Nucleic can't check "
                + "where its git settings come from, so it doesn't run git in it. Add the main repository's own folder "
                + "as the project instead."
        case .lfsStoreTooLarge:
            // M34 (round 6e, review A2, A2-4c; round 6h, H3-D159: the agent's route).
            return routed(
                "Nucleic didn't run git in \(subject): its Git LFS store (the `lfs` folder inside `.git`) holds more "
                    + "files and folders than Nucleic checks (\(Self.grouped(Self.lfsStoreEntryLimit))) before it lets git "
                    + "start Git LFS in a repository agents can change.",
                "Ask the agent of one of this project's chats \(lead)`git lfs prune`, which deletes the local copies of "
                    + "Git LFS files that are already pushed and no longer checked out (it needs Git LFS in the sandbox)."
                    + "\(reason) Then try again.")
        case .unreadableState:
            // M37 (round 6f, review RA, S3-2). Round 6k (H3-D220; RJ1-4): M37', what to look for and where, and that
            // `FETCH_HEAD` can be deleted. It names no git command, so it is not built through `withAgentRoute`.
            return "Nucleic didn't run git in \(subject): a file in the repository's git folder that Nucleic checks "
                + "before running git couldn't be read, or is much larger than git makes it in normal use. Nucleic runs "
                + "no git there until that changes. In Finder, open the project's folder, press Shift-Command-Period to "
                + "show hidden items, and open the `.git` folder: check with Get Info that you can read it and the files "
                + "in it, and look for a very large file, such as `FETCH_HEAD`, a file in `logs`, or one in "
                + "`rebase-merge`, `rebase-apply` or `sequencer`. `FETCH_HEAD` can be deleted (git writes it again at the "
                + "next fetch); for any other file, ask the agent of one of this project's chats to remove it. Then try "
                + "again."
        case .readTimedOut:
            // M38 (round 6f, RB-11; round 6g, H3-D133 revised: one cause, the read's bound).
            return "Nucleic stopped a git read in \(subject): git didn't answer within "
                + "\(Int(GitRunner.unprofiledReadTimeout)) seconds, and in a repository agents can change Nucleic doesn't "
                + "wait longer. A setting in the repository's git config may be the cause (for example an include of a "
                + "file that never finishes reading), or the disk was slow. Look at the `config` file in the repository's "
                + "`.git` folder with a text editor, then try again."
        case .noRepository:
            // New in landing 1 (no number); `subject` is not used.
            return "Nucleic didn't run git: no repository was found where one is expected, and the folder lies inside "
                + "a sandboxed folder, so Nucleic doesn't look further up. Check that the project folder still holds its "
                + "repository."
        }
    }

    /// `50,000`: digits in groups of three with commas, as the texts write numbers.
    private static func grouped(_ number: Int) -> String {
        let digits = Array(String(number))
        var result = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { result.append(",") }
            result.append(digit)
        }
        return result
    }
}

/// Device and inode of C, T and W, taken at the check (section 3.5.4).
struct HostGitLocationIdentity: Sendable, Equatable {
    let common: SessionFileOpen.Identity
    let admin: SessionFileOpen.Identity?
    /// `<T>/commondir`'s content as read at the check; nil for a main checkout.
    let commondirContent: String?
    /// The work tree's own entry, by `lstat` (a link has an identity of its own); nil for a bare repository.
    let workTree: SessionFileOpen.Identity?
    /// Section 3.5.1 step 5a: `objects`, `refs`, `logs` and `worktrees` under C, by `lstat`, keyed by name; an absent
    /// child has no key.
    let commonChildren: [String: SessionFileOpen.Identity]

    /// `lstat` of `path`; nil when it is missing. Used by the after-call check and by parts H and K0.
    static func workTreeIdentity(_ path: String) -> SessionFileOpen.Identity? {
        #if os(Windows)
        // Foundation's attributes describe the entry itself, not a link's target.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return nil }
        return SessionFileOpen.Identity(device: device, inode: inode)
        #else
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
        #endif
    }
}

/// What changed between the check and the after-call check (section 3.5.4).
enum HostGitLocationChange: String, Sendable, Equatable, CaseIterable {
    case commondir
    case commonIdentity = "common-identity"
    case adminIdentity = "admin-identity"
    case workTreeIdentity = "worktree-identity"
    case commonChildIdentity = "child-identity"   // section 3.5.1 step 5a
}

/// The app-owned profile's location (section 3.12), used by every profiled call. One per git directory (3.12.2), so
/// `commonDirectory` is `P/main` or `P/wt-<16 hex>`.
struct HostGitReadLocation: Sendable, Equatable {
    let commonDirectory: String     // S of the location's git directory
    let globalConfigPath: String    // S/global
    /// The repository's filter names for row g of 3.6.1 (at most 16), passed only to staging verbs.
    let requiredFilters: [String]
    /// The carried `extensions.partialclone` is set (3.12.4).
    let isPartialClone: Bool
    /// False when the promisor's URL is not https, ssh or http, or the repository has `http.*` keys; then a
    /// work-tree-writing verb is refused before spawn (M13).
    let partialCloneFetchMatchesPlainGit: Bool
    /// `.excludesOutsideRepository` when the staging verbs are unavailable here (M11b); nil otherwise.
    let stagingUnavailable: HostGitProfileFailure?
    /// H3 landing 1b (the origin pin): the repository's own remotes as shown data (at most 16, shown forms only), for the
    /// Remotes card and the confirmation sheet. Never carried into `S`.
    var repositoryRemotes: [HostGitRepositoryRemote] = []
    /// H3 landing 1b (S3): the repository marks itself a partial clone (`extensions.partialclone`, or a
    /// `remote.<n>.promisor = true` as git 2.54 writes it). Nothing of the repository's own promisor remote is carried;
    /// for a location with a registered pin the runner supplies one promisor remote of its own making (`originPromisor`).
    var repositoryMarksPartialClone: Bool = false
    /// The repository's `partialclonefilter`, only when it parses as one of git's filter specs
    /// (`HostGitReadRepository.validFilterSpec`); nil otherwise.
    var partialCloneFilterSpec: String? = nil
}

/// One of the repository's own remotes, as data for the card and the sheet (H3 landing 1b). The raw address is never kept:
/// the shown forms hold no user-info, query or fragment; `suggestable` holds the first address without its password, for
/// the sheet's prefill only (never logged, never put into a text).
public struct HostGitRepositoryRemote: Sendable, Equatable {
    /// Shown through `HostGitRefusal.shownName`: escaped, bounded, and already in curly quotation marks (“origin”).
    /// For display only: ask `isNamed(_:)` whether this is the remote called so.
    public let name: String
    public let shownFetchURL: String
    public let shownPushURL: String?
    let suggestable: String?
    /// What `HostGitOriginPinRules.problem(with:)` said about the raw first address (nil: it can be pinned as it is);
    /// `.carriesPassword` with a non-nil `suggestable` means the sheet offers the address without its password.
    let suggestProblem: HostGitPinnedURLProblem?
    /// The remote's name as the repository spells it; internal, never shown, never logged (an agent chose it).
    let plainName: String
    /// The first address with its password and a token-shaped user name taken out, whatever its kind (a folder and
    /// `file://` included): what Convert writes into the new clone's own `origin` as repository data. Never shown,
    /// never logged, never a pin.
    let dataAddress: String?

    init(
        name: String, shownFetchURL: String, shownPushURL: String?, suggestable: String?,
        suggestProblem: HostGitPinnedURLProblem? = nil, plainName: String = "", dataAddress: String? = nil
    ) {
        self.plainName = plainName
        self.name = name
        self.shownFetchURL = shownFetchURL
        self.shownPushURL = shownPushURL
        self.suggestable = suggestable
        self.suggestProblem = suggestProblem
        self.dataAddress = dataAddress
    }

    /// Whether the repository calls this remote `plain` (compared by the repository's own spelling, never the shown,
    /// quoted `name`): the one test everything that asks "is this `origin`" or "is this the pin's remote" uses.
    public func isNamed(_ plain: String) -> Bool { plainName == plain }
    public var isNamedOrigin: Bool { plainName == "origin" }
}

/// One carried key's new values after a profiled call (section 3.12.4, the config replay). Empty `values` means unset;
/// a `nil` element is an entry with no value.
struct HostGitConfigChange: Sendable, Equatable {
    let key: String
    let values: [String?]
}

/// `value == nil` is an entry written with no `=` (`[rerere]` then `enabled`), which git reads as `true` for a boolean; it
/// is never the same as `""`. Writers emit it as a bare name (`\t<name>`, or `-c <key>` on the command line).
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
    /// Round 6d (H1-2), an addition: which signing keys the repository's own config files set (`local` and `worktree`
    /// scope of the same probe), for `HostGitHardening.signingPlan` only.
    var repositorySigning = HostGitRepositorySigning()
    /// Round 6f (S2-3): the probe failed; nothing is known of the user's programs. Commit-making calls are refused.
    var probeFailed = false
    /// Round 6f (S2-4): the user's own system or global config has an `includeIf "hasconfig:…"` or `"onbranch:…"` section.
    var repositoryStateIncludes = false
    /// Round 6f (S2-5): the user's own `user.email` (system or global scope, a user file), the last value.
    var userEmail: String? = nil
    /// Round 6f (RB-8): the user's own system or global config defines a filter driver other than `lfs`.
    var otherFilterDrivers = false
    /// Round 6g (review RB, RB6f-1; H3-D127 revised): the repository's own committer address, from its own two files only
    /// (`<C>/config`, `<G>/config.worktree`): the last `committer.email`, else the last `user.email`. Read for the notice
    /// only (M45), never for the decision.
    var repositoryCommitterEmail: String? = nil

    static let none = HostGitUserPrograms(
        credentialHelpers: [], sshCommand: nil, signing: [], lfsFilter: [],
        repositoryDefinesLFS: false, droppedEntries: 0, truncated: false)
}

/// Round 6d (honest-use review H1-2), an addition: the signing keys the repository's own config files set. These records
/// are agent-written in a project agents can change, so for such a repository only the NAMES are kept: they decide that the
/// repository names a key or program of its own (so that the unsigned fallback and its notice are true), and no value of
/// theirs is ever stored, pinned, passed or logged. For a location exempt under 3.6.6 (no agent can write it) git reads
/// those entries itself through `S/config`, and they are kept with their values so that the signing answer for plumbing is
/// the one git gives porcelain.
struct HostGitRepositorySigning: Sendable, Equatable {
    /// Normalised (`user.signingkey`, `gpg.format`, `gpg.ssh.program`, ...): the section and name in ASCII lower case.
    var names: Set<String> = []
    /// The entries with their values, in file order; empty unless the location is exempt.
    var exemptEntries: [HostGitKeyValue] = []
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
    static var effective: HostGitSpawnPolicy {
        #if DEBUG
        if let override = testOverride { return override }
        #endif
        return current
    }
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
    /// Section 3.6.6: set by the app runner from `trust.keepsRepositoryPrograms(commonDirectory:)`; when true, `prepare`
    /// omits rows c1, c2, d1 and d2 and the snapshot's `GIT_SSH_COMMAND`, and keeps `GIT_SSH`.
    let keepsRepositoryPrograms: Bool
    /// H3 landing 1b (the origin pin, C4): the Git LFS endpoints this call pins as fixed `-c` entries (`lfs.url` and
    /// `lfs.pushurl`); nil when the call has none. Set by the runner for a non-exempt location's push and staging calls.
    var originLFSEndpoints: HostGitLFSEndpointPin? = nil
    /// H3 landing 1b (S3): for a call in a location the pin governs that HAS a registered pin and whose repository marks
    /// itself a partial clone, the ONE promisor remote of the app's own making (a fixed name, the pin's fetch address as
    /// its `url`, the repository's `partialclonefilter` only when it is a valid filter spec). Emitted as fixed `-c`
    /// entries, which git hands to the lazy fetch it starts; nothing of the repository's own promisor remote is carried.
    var originPromisor: HostGitPromisorPin? = nil
    /// H3 landing 1b (S3): true for a call in a location the pin governs that has NO registered pin: lazy fetching is
    /// switched off (`GIT_NO_LAZY_FETCH=1`), so no repository-written address is ever contacted. A call that needs a
    /// missing object then fails with git's own error; the confirmation sheet (the Remotes card's "Confirm Address…")
    /// is the way out, after which lazy fetches go to the pin.
    var originLazyFetchOff: Bool = false
}

/// The promisor remote the app supplies for a pinned partial clone (S3).
struct HostGitPromisorPin: Sendable, Equatable {
    /// Fixed, chosen by the app, never taken from the repository.
    static let remoteName = "nucleic-pin"
    let url: String
    let filter: String?
}

/// The two Git LFS endpoints of a pinned call: where objects are downloaded from and where they are pushed to.
struct HostGitLFSEndpointPin: Sendable, Equatable {
    let url: String
    let pushURL: String
}

/// The argv and environment `HostGitHardening.prepare` gives the runner to spawn (section 3.1).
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
    /// otherwise. `fixUpPath` is the one path the app passed to `worktree add <path>` or `worktree move <old> <new>` (the
    /// fix-up touches nothing else); `journaled` says a pending replay was written to the journal before the spawn.
    let profile: HostGitReadLocation?
    let profileConfigBefore: [HostGitKeyValue]
    let fixUpPath: String?
    let journaled: Bool
    /// The call's arguments after the verb, for the replay's rename detection (`remote rename X Y`).
    let arguments: [String]
    /// For `worktree remove --force <path>`, the admin directory's name as the `<C>/worktrees` listing gives it, taken
    /// before the spawn (`HostGitProfile.listedAdminDirectoryName`); after a successful removal the runner removes that
    /// name's `S`. Nil for every other call, and nil when `<path>`'s location is refused or the listing gives no name: then
    /// the call runs as it would, nothing is removed after it, and the next build's `HostGitProfile.sweep` removes the
    /// orphaned `S` (data only).
    let removedAdminDirectoryName: String?
    /// The profile's config (`S/config`) as it was before the spawn; nil when the call is not profiled or the read failed.
    var profileConfigBytesBefore: Data? = nil
    /// Round 6h (H3-D167; Y6g-1): the builder's first-URL rule applies to this call's profile (`!keepsRepositoryPrograms`); the replay reduces `<C>/config` by it.
    var firstURLOnly: Bool = false

    static let nothing = HostGitAfterCall(
        location: nil, identity: nil, verbClass: .read, verb: "",
        profile: nil, profileConfigBefore: [], fixUpPath: nil, journaled: false, arguments: [],
        removedAdminDirectoryName: nil)
}

/// Round 6d (delta review 8 (C), honest-use review section 7 rule 4): the operation git records as unfinished in a chat's
/// worktree when the app wants to commit there (`MERGE_HEAD`, `CHERRY_PICK_HEAD`, `REVERT_HEAD`). The raw value is git's verb.
enum HostGitPendingOperation: String, Sendable, Equatable, CaseIterable {
    case merge
    case cherryPick = "cherry-pick"
    case revert
    /// Round 6d, W4 (an addition): a `rebase-merge` or `rebase-apply` folder in the git directory. M17 then reads "a
    /// rebase is unfinished … (`git rebase --continue`) or abort it (`git rebase --abort`)", both git's own commands.
    case rebase
}

/// Round 6d: when the app commits a chat's work. The raw value is the notice's `detail` for `operationInProgress`.
enum HostGitCommitOccasion: String, Sendable, Equatable, CaseIterable {
    /// The commit at the end of a turn (`finalize(.auto)`).
    case turnEnd = "turn-end"
    /// Shipping or pushing a chat's branch (`finalizeForShip`).
    case ship
    /// Promoting a chat's work onto the base branch (nvrsion).
    case promote
    /// A transfer or hand-off snapshot of the chat (`commitStaged`'s other callers).
    case snapshot
}

/// Round 6d (delta review 9 F1): what the app was about to do when it found a folder it would mount or write reached
/// through a link inside the project. The raw value is the notice's `detail` for `linkedFolder`.
enum HostGitLinkedFolderStep: String, Sendable, Equatable, CaseIterable {
    /// `GitWorktreeManager.create`: the worktree base is reached through a link.
    case worktree
    /// The chat's container (or VM) start: a mount source built from the project's records is reached through a link.
    case chatStart = "chat-start"
    /// Round 6e (review B8): removing a chat's worktree (`GitWorktreeManager.removeWorktree`): the folder that holds it
    /// is reached through a link, which the app cannot tell from an agent's; the text says the way out.
    case removal = "worktree-removal"
    /// Round 6e (review B8): re-creating a reclaimed chat's worktree (`GitWorktreeManager.restore`).
    case restore = "worktree-restore"
    /// Round 6e (review B8): the shared working copy of nvrsion (`NvrsionTrunk.ensureTrunk`, `<repo>/.nucleic`).
    case trunk = "trunk-folder"
    /// Round 6e (review B8): a promotion's private worktree (`GitPromotion.begin`, `<repo>/.nucleic/promotions`).
    case promotion = "promotion-folder"
}

/// Round 6d (delta review 7 F2, F4): the call that sets a repository up. The raw value is git's verb and the notice's `verb`.
enum HostGitSetupVerb: String, Sendable, Equatable, CaseIterable {
    case initialise = "init"
    case clone
}

/// Round 6g (review RB, RB6f-8; H3-D148): the git verbs that make a commit git may sign; the one list
/// `HostGitHardening.prepare` (S2-3) and `GitRunner.HostGitArgs.makesCommits` read.
enum HostGitCommitVerbs {
    static let all: [String] = ["commit", "merge", "pull", "rebase", "cherry-pick", "revert", "am", "commit-tree"]
    /// By bytes.
    static func contains(_ verb: String) -> Bool { all.contains { HostPathBytes.same($0, verb) } }
}

/// Thrown by the runners before anything is spawned. Landing 2 adds a `config` case; no `switch` over this type outside
/// `Sources/NucleicCore/Git/HostGit*.swift` and `AppStore+HostGit.swift` may be exhaustive.
enum HostGitRefusal: Error, LocalizedError, Sendable, Equatable, CustomStringConvertible {
    case location(HostGitLocationRefusal, repositoryHash: String?)
    case gitLFSMissing
    /// Section 3.10: a change was detected in this repository earlier in this run.
    case quarantined(repositoryHash: String)
    /// Section 3.12.2: the app-owned profile could not be built or used (M11).
    case profileUnavailable(HostGitProfileFailure, repositoryHash: String)
    /// Section 3.12.2: a flag that would rewrite `shallow` through the profile's link.
    case shallowWriteInProfile(flag: String)
    /// Section 3.12.4: `branch -m|-M|--move`, `worktree prune`, `worktree repair`, `worktree remove` without `--force`, and
    /// the `commit` forms the pre-check does not decide. `argument` is the verb or flag.
    case verbRefusedInProfile(argument: String)
    /// Section 3.12.4 (M13): a work-tree write in a partial clone whose fetch could not match plain git's.
    case partialCloneWrite(repositoryHash: String)
    /// Section 3.12.4 (M14): `stash push` with a gitlink in the index.
    case stashWithGitlink(repositoryHash: String)
    /// Round 5a, an addition after the freeze (delta review 5, `h3-d-fix-3.md` item 5): a `merge` or `pull` that is not a
    /// fast-forward, refused because the index holds an entry for a submodule (or could not be checked). Such a merge
    /// makes git run `stash create`, which starts a second git inside the submodule under the submodule's own settings.
    /// It used `stashWithGitlink`, whose text speaks of uncommitted changes.
    case mergeWithGitlink(repositoryHash: String)
    /// Round 6d (delta review 8 F1, M16): `MERGE_AUTOSTASH` (or a rebase's `rebase-merge/autostash`,
    /// `rebase-apply/autostash`) exists in the call's git directory, so a `merge` (every form), `pull`, `commit` or
    /// `rebase --abort|--continue|--skip|--quit` is refused. `verb` is git's verb of the refused call; the text shows
    /// only a fixed phrase chosen by it (`merge`, `pull`: "merge"; `commit`; `rebase`; anything else: "run git").
    /// Round 6e (review A1 S2-1): every form of `merge`, `rebase`, `cherry-pick`, `revert` and `am` but a lone `--quit`,
    /// and every `pull` and `commit`. Round 6e (review B, B5): `folder` is the folder the user must act in (the call's work
    /// tree, or its git directory without one), shown escaped and bounded (`autostashText`); nil shows a general phrase.
    case autostashPresent(verb: String, repositoryHash: String, folder: String? = nil)
    /// Round 6d (delta review 8 F2 and (C), M17): a merge, cherry-pick or revert is unfinished in a chat's worktree when
    /// the app wants to commit there; the commit is not made and the chat's changes stay in the worktree, uncommitted.
    case operationInProgress(HostGitPendingOperation, occasion: HostGitCommitOccasion, repositoryHash: String)
    /// Round 6d (T6): the repository uses a git extension this version does not carry (the profile builder's
    /// `unknownExtension`, now with the extension's name, the part after `extensions.`). `name` is shown only in the
    /// checked form (1 to 40 ASCII letters, digits, `-` and spaces); otherwise the text says "a git extension".
    case unknownExtension(name: String, repositoryHash: String)
    /// Round 6d (T10, M28): a fetch, pull or push to a remote whose URL uses git's own unencrypted protocol (`git:`).
    /// `remoteName` is shown only as `plainRemoteName` accepts it; nil or anything else is not shown.
    case gitProtocolRemote(remoteName: String?)
    /// Round 6d (delta review 9 F1, M29): the project's worktree folder (by default `.nucleic/worktrees` inside the project),
    /// or another folder the app is about to mount into a container, is reached through a link inside the project.
    case linkedFolder(HostGitLinkedFolderStep)
    /// Round 6d (delta review 7 F2, M31): the folder `init` or `clone` wrote into was replaced while git ran; the result is
    /// not used and the location is quarantined until the app restarts. Nil hash when there is no repository yet to name.
    /// Round 6e (review A1, S3-3): `beforeSpawn` true when the check right before the spawn found it (git never ran; its
    /// own wording), false when the walk after the call did ("replaced while git ran").
    case setupDestinationReplaced(HostGitSetupVerb, repositoryHash: String?, beforeSpawn: Bool = false)
    /// Round 6f (RA S1-1, H3-D124): a clone inside an agent-writable root whose destination lies on another device than the
    /// app's staging folder; refused before git runs (M39).
    case cloneAcrossVolumes
    /// Round 6h (H3-D167; review Y, Y6g-1): a profiled `remote` or `config` call git completed whose change the replay could not
    /// write into `<C>/config` (contradicted there, or its lock not taken), so the change is not kept (M51).
    case settingsChangeNotSaved(repositoryHash: String)
    /// Round 6h (supervisor's item to W1; package finding S8-1, Y6g-3): a git (or git-lfs, gh, other program) the runner
    /// started printed more on its standard output or its standard error than the runner keeps of one stream for that
    /// call, so its whole process group was killed and reaped as at a time-out, and the call failed with this instead of
    /// a cut answer a caller could take for a whole one. No path, no number, no command.
    case outputTooLarge
    /// Round SB1 (M117; the owner's B-1 to B-3): the operating-system confinement the switch asks for cannot protect this call
    /// (`HostGitConfinementUnavailable` says why, as a fixed code), so a call that writes is not run, never run unprotected
    /// and never retried without the protection. Thrown before git starts, or after the helper reported that it could not
    /// start git (nothing ran). No path, no value.
    case confinementUnavailable(HostGitConfinementUnavailable, repositoryHash: String)
    /// Round SB1 (M118): the confinement refused a write git believed was inside the project (a link in the project led
    /// outside it); the repository is quarantined until the app restarts, as for any change found during a call. `halfDone`
    /// lists the operation state git left in the git directory (empty: none). Git may have changed the project before it
    /// stopped. The interim wording; the final one belongs to round SB2.
    case confinedWriteStoppedOutside(repositoryHash: String, halfDone: HostGitHalfDoneState)

    /// The case's text in section 3.10's table of refusal texts (H3-D119): no path, no hash, no value; "this repository"
    /// in place of the display name; `flag` and `argument` shown only in the checked form that table gives.
    var description: String {
        switch self {
        case .location(let refusal, let repositoryHash):
            // Round 6d: one text per cause (T1, T2, T3, rules 1 and 5), shared with the banner. Round 6i (H3-D175): the
            // hash decides the agent route.
            return refusal.text(subject: Self.thisRepository, repositoryHash: repositoryHash)
        case .gitLFSMissing:
            // Round 6h (H3-D159): no push from elsewhere is advised; installing git-lfs is the safe step.
            return "Nucleic didn't push: this repository uses Git LFS, and Nucleic couldn't use git-lfs for it (git-lfs "
                + "isn't installed on this Mac, or the repository's Git LFS server is a folder on this Mac, which Nucleic "
                + "doesn't contact). Pushing without it would leave the remote with files missing their content. Install "
                + "git-lfs on this Mac, outside the folders agents work in, and try again; if the Git LFS server is a "
                + "folder on this Mac, give the repository a Git LFS server with an https or ssh address."
        case .quarantined:
            // M87 (round 6i, T6h-8: "Check the repository's git settings" had no safe means; the agent shows them).
            return "Nucleic has stopped running git in this repository until you restart Nucleic: its git settings "
                + "changed while Nucleic was running git, which is what an attempt to slip a program past Nucleic's "
                + "checks looks like. Ask the agent of one of this project's chats to show you the repository's git "
                + "settings, then restart Nucleic."
        case .profileUnavailable(let failure, _):
            switch failure {
            case .excludesOutsideRepository:
                return Self.excludesOutsideText(subject: Self.thisRepository)
            case .usersExcludesInsideRoot:
                return Self.usersExcludesInsideRootText(subject: Self.thisRepository)
            case .usersExcludesFileForm, .usersAttributesFileForm:
                return Self.usersFileFormText(failure, subject: Self.thisRepository)
            default:
                // M11's first sentence (M26 for `repositoryBusy`).
                return "Nucleic paused git in this repository: it couldn't prepare the private copy of git settings it "
                    + "runs git with, so it didn't run git there (\(Self.reason(failure)))."
            }
        case .shallowWriteInProfile(let flag):
            let shown = Self.checked(flag).map { "`\($0)`" } ?? "that option"
            // Round 6h (H3-D159): the agent's route, no command named (the flag came from a caller).
            return "Nucleic didn't run git with \(shown): that option rewrites the repository's record of a shallow "
                + "clone, which Nucleic can't do safely through its private copy of the git settings. Ask the agent of "
                + "one of this project's chats to do it."
        case .verbRefusedInProfile(let argument):
            // Round 6g (H3-D142): the command is named as git's `<argument>`, never as a span starting with `git`.
            // Round 6h (H3-D159): the agent's route.
            let shown = Self.checked(argument).map { "git's `\($0)`" } ?? "this command"
            return "Nucleic didn't run \(shown): Nucleic runs git with a private copy of the repository's settings, and "
                + "this command can't run faithfully that way. Ask the agent of one of this project's chats to do it."
        case .partialCloneWrite:
            // Round 6h (H3-D159): the agent's route, or a full clone.
            return "Nucleic didn't change files in this repository: it is a partial clone, and the files it would need "
                + "are fetched from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs "
                + "this repository's own network settings). Ask the agent of one of this project's chats to do it, or "
                + "add a full clone (made without `--filter`) as the project instead."
        case .stashWithGitlink:
            return Self.stashWithGitlinkText(subject: Self.thisRepository)
        case .mergeWithGitlink:
            return Self.mergeWithGitlinkText(subject: Self.thisRepository)
        case .autostashPresent(let verb, let repositoryHash, let folder):
            return Self.autostashText(
                verb: verb, subject: Self.thisRepository, folder: folder, repositoryHash: repositoryHash)
        case .operationInProgress(let operation, let occasion, _):
            return Self.operationInProgressText(operation, occasion: occasion, subject: Self.thisRepository)
        case .unknownExtension(let name, _):
            return Self.unknownExtensionText(name: name, subject: Self.thisRepository)
        case .gitProtocolRemote(let remoteName):
            return Self.gitProtocolRemoteText(remoteName: remoteName)
        case .linkedFolder(let step):
            return Self.linkedFolderText(step, subject: "this project")
        case .setupDestinationReplaced(let verb, _, let beforeSpawn):
            return Self.setupDestinationReplacedText(verb, beforeSpawn: beforeSpawn)
        case .cloneAcrossVolumes:
            // M39 (round 6f, RA S1-1).
            return "Nucleic didn't make the clone: its destination lies inside a folder agents can change, on another "
                + "disk than Nucleic's data folder. Nucleic makes such a clone in its own data folder first and moves it "
                + "into place when git has finished, which can't be done across disks. Choose a destination on the same "
                + "disk as Nucleic's data folder (usually the disk of your home folder), or one outside the folders "
                + "agents work in."
        case .settingsChangeNotSaved:
            // M51 (round 6h, H3-D167; review Y, Y6g-1). Round 6i (M51', X6h-8): git had already moved or removed a renamed
            // or removed remote's branches; the added sentence is conditional, so it is true for every form. Round 6j
            // (M51'', Y6i-5, T6i-13): "or saved only part of it" (the replay may have written some keys), and the agent
            // shows the setting (a bare "check" had no safe means).
            return "Nucleic didn't save this change to the repository's git settings, or saved only part of it: they "
                + "changed while git ran (an agent or another git program wrote the same setting), or Nucleic couldn't "
                + "lock them in time, so Nucleic kept what is there now. Ask the agent of one of this project's chats to "
                + "show you the setting, then try again. If the change renamed or removed a remote, git had already "
                + "moved or removed that remote's branches."
        case .outputTooLarge:
            // M81 (round 6i, T6h-16; H3-D178): raised for git, gh and pass-through programs alike, so it names no program.
            // Round 6j (M81', T6i-5): true for every raiser (a reading call is killed at the limit, the LFS push step too,
            // a spliced call stops before its next batch, a changing call is let finish): "if that program was changing
            // the repository, some or all of its change may be in place".
            return "Nucleic didn't use the result of a program it ran for this repository: the program printed more than "
                + "Nucleic reads in one call. If that program was changing the repository, some or all of its change may "
                + "be in place although Nucleic reports a failure. Ask the agent of one of this project's chats to look "
                + "at the repository before you try again."
        case .confinementUnavailable(let reason, _):
            // M117 (round SB1).
            return HostGitNoticeTexts.confinementUnavailableText(reason, subject: Self.thisRepository)
        case .confinedWriteStoppedOutside(let repositoryHash, let halfDone):
            // M118 (round SB1, interim wording).
            return HostGitNoticeTexts.confinedRefusalText(
                markers: halfDone.markers, subject: Self.thisRepository, folder: nil, repositoryHash: repositoryHash)
        }
    }

    /// Round 6i (H3-D178; X6h-4): true when this refusal proves that git (or the other program) wrote nothing: every
    /// refusal raised before the spawn, and those whose call wrote nothing the caller must account for. False for
    /// `outputTooLarge` (a changing call was let finish: its change may be in place) and `settingsChangeNotSaved` (git
    /// completed the change; only Nucleic's copy into the repository's config was not made). A clone's `catch` asks this
    /// instead of `is HostGitRefusal` before it says what is left (M47). Exhaustive on purpose: a new case must decide.
    var provesNothingWasWritten: Bool {
        switch self {
        case .outputTooLarge, .settingsChangeNotSaved, .confinedWriteStoppedOutside:
            // A confined call that was stopped part-way may have changed the project before it stopped (round SB1).
            return false
        case .location, .gitLFSMissing, .quarantined, .profileUnavailable, .shallowWriteInProfile, .verbRefusedInProfile,
             .partialCloneWrite, .stashWithGitlink, .mergeWithGitlink, .autostashPresent, .operationInProgress,
             .unknownExtension, .gitProtocolRemote, .linkedFolder, .setupDestinationReplaced, .cloneAcrossVolumes,
             .confinementUnavailable:
            return true
        }
    }

    /// Round 6i (H3-D175): `text` (a text that names a git command for a chat's agent), or, when the chats of the
    /// repository with this hash run on the Mac without a sandbox (`HostGitTrust.current.agentsRunOnHost`), its first
    /// sentence `whatHappened` followed by `agentRouteWithheld` (M68): no command, and the way out. `whatHappened` must be
    /// exactly `text`'s first sentence (callers build `text` as `whatHappened + " " + rest`; no string is parsed). Read
    /// when the text is made, so it follows the snapshot of that moment. Nil hash: `text`.
    /// Round 6k (H3-D216; RJ5-1, RJ1-5): a refusal that carries the route key (`outsideAgentFoldersRouteKey`: its folder
    /// lies outside every agent-writable folder) shows its first sentence followed by `outsideAgentFoldersRouteText` (M96),
    /// which claims nothing about any project's sandbox setting; a host-run project's hash keeps M68.
    static func withAgentRoute(_ text: String, whatHappened: String, repositoryHash: String?) -> String {
        if repositoryHash == outsideAgentFoldersRouteKey { return whatHappened + " " + outsideAgentFoldersRouteText }
        return HostGitTrust.current.agentsRunOnHost(repositoryHash: repositoryHash)
            ? whatHappened + " " + agentRouteWithheld : text
    }

    /// Round 6j (H3-D188; S6i-1): the value a refusal raised before any repository is known (the resolver's failures)
    /// carries in `repositoryHash`, in place of a hash, when its folder lies outside every agent-writable folder: no
    /// sandbox mounts such a folder, so no agent can act there "in its sandbox" and the route is withheld
    /// (`HostGitTrustSnapshot.agentsRunOnHost`). Never a hash (it holds a colon).
    static let outsideAgentFoldersRouteKey = "route:outside-agent-folders"

    /// Round 6j (H3-D188): `outsideAgentFoldersRouteKey` when `workTree` lies outside every agent-writable folder
    /// (`!AgentWritableFolders.contains`), else nil (the sandboxed form, as before). An empty `workTree` gives nil. Pure
    /// but for the containment question, which may `lstat`/`realpath` (callers run off the main actor). The ONE switch of
    /// H3-D188's refusal side. Round 6k (H3-D216): a text built through `withAgentRoute` with the key shows M96
    /// (`outsideAgentFoldersRouteText`), not M68.
    static func routeKey(forWorkTree workTree: String) -> String? {
        guard !workTree.isEmpty else { return nil }
        return AgentWritableFolders.contains(workTree) ? nil : outsideAgentFoldersRouteKey
    }

    /// M68 (round 6i, H3-D175): the withheld form's tail, after the first sentence.
    static let agentRouteWithheld = "This project's chats run on your Mac without a sandbox, so Nucleic doesn't name a "
        + "git command for them to run here. To have one of its chats fix this in a sandbox, turn the project's sandbox "
        + "on in the project's settings, then try again: Nucleic then names the step."

    /// H3-D216 / M96: the withheld form's tail for a refusal that carries `outsideAgentFoldersRouteKey` (round 6k; RJ5-1,
    /// RJ1-5). Shown after the refusal's first sentence, only through `withAgentRoute`; it claims nothing about any
    /// project's sandbox setting (its "sandbox" words are allowed: it is a route text).
    static let outsideAgentFoldersRouteText = "This folder lies outside every folder Nucleic shares with a chat's sandbox, "
        + "so Nucleic doesn't name a git command for an agent to run here. If the folder belongs to one of your projects, "
        + "move it back inside that project's folder, or add it to Nucleic as a project, then try again."

    /// M82 (round 6i, T6h-23): appended (after one space) to the carried-patch note "Your uncommitted changes couldn't be
    /// applied here — they're saved as `.nucleic/carried-changes.patch` in this worktree."
    static let carriedPatchNoteTail = "Ask this chat's agent to apply it."

    /// M89 (round 6i, H3-D181): the branch deletion's text when git's stderr is empty.
    static let branchDeleteFailedNoReason = "git couldn't delete the branch and gave no reason."

    /// Round 6i (T6h-26): `stderr` is M54 (`setupReserveFailedStderr`) for either verb and any errno: the fixed opening
    /// and the fixed ending (its final line break optional), one line. A reservation failure says "nothing was
    /// downloaded" itself, so the caller skips M47.
    static func isSetupReserveFailure(_ stderr: String) -> Bool {
        let bytes = Array(stderr.utf8)
        let body = bytes.last == 0x0A ? Array(bytes.dropLast()) : bytes
        guard !body.contains(0x0A) else { return false }
        let ending = Array("); nothing was downloaded".utf8)
        return HostGitSetupVerb.allCases.contains { verb in
            let opening = Array("fatal: Nucleic couldn't create the destination folder for the \(verb.rawValue) (".utf8)
            return body.count > opening.count + ending.count && body.starts(with: opening)
                && body.suffix(ending.count).elementsEqual(ending)
        }
    }

    /// M83a (round 6i, H3-D181): git's own words behind a label, escaped and bounded: "git reported: “<stderr trimmed,
    /// escaped by `GitRecoveryText.escaped`, at most 300 code points>”". Used by `GitError.description`, the Remotes card
    /// and the branch deletion text.
    static func gitWordsLabel(_ stderr: String) -> String {
        "git reported: \u{201C}"
            + GitRecoveryText.escaped(stderr.trimmingCharacters(in: .whitespacesAndNewlines), limit: 300) + "\u{201D}"
    }

    /// The subject of every refusal text: refusals carry no display name (H3-D119).
    static let thisRepository = "this repository"

    /// Section 3.10's fixed phrase for M11's `<reason>`. Round 6d: `buildFailed` corrected (T5: it also covers a failed
    /// listing, a failed step 5a check and an unwritten journal); `unknownExtension` reworded (T6); `repositoryBusy` new
    /// (M26). The two staging failures have texts of their own and never reach this phrase in a description.
    static func reason(_ failure: HostGitProfileFailure) -> String {
        switch failure {
        case .dataRootExposed: return "Nucleic's data folder is inside a sandboxed folder"
        case .unreadableConfig: return "the repository's git settings couldn't be read"
        case .unknownExtension: return "the repository uses a git extension this version of Nucleic doesn't support"
        case .buildFailed:
            return "the copy couldn't be written or checked; the disk may be full, or the repository's git folder "
                + "changed while Nucleic was reading it"
        case .unwritableEntry: return "a git setting couldn't be copied safely"
        case .tooManyFilters: return "the repository defines more than 16 git filters"
        case .excludesOutsideRepository:
            return "the repository's git settings name a file outside the repository that your global git config doesn't name"
        case .usersExcludesInsideRoot:
            return "your global list of ignored files or file attributes lies inside a folder agents can change"
        case .usersExcludesFileForm:
            return "your global git config names the list of ignored files in a form Nucleic can't place"
        case .usersAttributesFileForm:
            return "your global git config names the file attributes file in a form Nucleic can't place"
        case .repositoryBusy:
            // M26 (round 6g, review RC, RC6f-8: no number; a wait can last up to about twice the bound).
            return "another git call of Nucleic was working in this repository (in this copy of Nucleic or in another "
                + "one, such as a release, canary or development build) and didn't finish while Nucleic waited for it"
        }
    }

    // MARK: Texts shared with the banner (`HostGitNoticeTexts`), with `subject` naming the repository

    /// M11b: the repository's own `core.excludesFile` or `core.attributesFile` names a file outside it (unchanged wording).
    static func excludesOutsideText(subject: String) -> String {
        "Nucleic didn't commit in \(subject): its git settings take the list of ignored files (or file attributes) from a "
            + "file outside the repository that your global git config doesn't name. Agents can change that setting, so "
            + "Nucleic could commit files you meant to keep out. Move that file into the repository or name it in your "
            + "global git config. Change counts keep updating."
    }

    /// M27 (T4, delta review 7 F1): the user's own file, or git's default one, lies inside an agent-writable root.
    static func usersExcludesInsideRootText(subject: String) -> String {
        "Nucleic didn't commit in \(subject): the list of ignored files (or file attributes) your git uses, named in "
            + "your global git config or git's default file in your `.config` folder, lies inside a folder agents can "
            + "change, so an agent could make Nucleic commit files you meant to keep out. This stops commits in every "
            + "project. Move that file out of the project folder and point `core.excludesFile` (or "
            + "`core.attributesFile`) at its new place. Change counts keep updating."
    }

    /// M35 (round 6e, review A2, A2-7): the user's own `core.excludesFile` (or `core.attributesFile`) is written as
    /// `~<name>/…`, with `%(prefix)`, as a relative path, or with no value, which Nucleic cannot place; it no longer uses
    /// an empty list in its place. Names the setting and the forms; no path, no value, no `/` (the banner's rule).
    static func usersFileFormText(_ failure: HostGitProfileFailure, subject: String) -> String {
        let attributes = failure == .usersAttributesFileForm
        let setting = attributes ? "`core.attributesFile`" : "`core.excludesFile`"
        let what = attributes ? "file attributes" : "list of ignored files"
        return "Nucleic didn't commit in \(subject): your global git config sets \(setting) in a form Nucleic can't place "
            + "(a tilde followed by a user name, git's `%(prefix)`, a relative path, or no value), so Nucleic can't tell "
            + "which \(what) your git uses, and committing without it could add files you meant to keep out. This stops "
            + "commits in every project. Write the path in full from the top of the disk, or start it with a tilde and a "
            + "slash for your home folder, then try again. Change counts keep updating."
    }

    /// M14, corrected in round 6d (R6-5): the app's one `stash push` sets changes aside before a merge, so the text says
    /// both what was not done (the merge) and why (the setting aside).
    static func stashWithGitlinkText(subject: String) -> String {
        "Nucleic didn't merge into \(subject): it would first have to set aside the project folder's uncommitted changes, "
            + "and doing that in a repository with a submodule would run git inside the submodule with settings agents "
            + "can change. Ask the agent of one of this project's chats to commit those changes or set them aside, then "
            + "try again."
    }

    /// M14b, corrected in round 6d (R6-5): the gate also refuses when it could not read the checked copy (code
    /// `merge-index`). Four sentences, no path, no submodule name.
    static func mergeWithGitlinkText(subject: String) -> String {
        "Nucleic didn't merge in \(subject) because it has submodules, or because Nucleic couldn't check whether it has "
            + "any. A merge would run each submodule's own git settings on this Mac, and agents can change those. "
            + "Updating by fast-forward still works. To merge, ask the agent of one of this project's chats to do the "
            + "merge."
    }

    /// M16 (delta review 8 F1, honest-use review section 7 rule 3). `verb` only selects a fixed phrase. Round 6e (review B,
    /// B5): the text names the folder to act in (`folder`, shown by `autostashPlace`: its last component, escaped and
    /// bounded) and leads with
    /// the forms that only STORE the set-aside changes (`git merge --quit`; `git rebase --quit` for a rebase in progress:
    /// `save_autostash`, 2.47.3 "Autostash exists; creating a new stash entry."), no longer with `--continue` and `--abort`,
    /// which APPLY them. It no longer claims "a merge or rebase started outside Nucleic is still in progress" (a planted
    /// entry alone is enough). Round 6h: the sentence for git older than 2.44 (an `update-ref` of `MERGE_AUTOSTASH`) is
    /// gone with the user's commands; the agent's own git is the one that runs.
    /// Round 6h (H3-D159, replacing round 6f's and 6g's guarded commands for the user, H3-D142): no option makes a git
    /// command safe for the user in a repository an agent can write (git follows links the agent puts in `.git`, runs the
    /// repository's aliases and hooks, and starts children the options do not reach). So the commands are for the agent of
    /// one of the project's chats, in its sandbox, each right after `agentCommandLead`, and the text ends with
    /// `agentSandboxReason`. The call's work tree (a chat worktree, the project folder, the trunk or a control clone) is
    /// mounted in the chat's container. No app action: the refusal happens inside a ship, not on a recovery item.
    /// Round 6k (RJ5-7, M16''): the agent of one of this project's chats, working in that folder (the folder may be the
    /// project folder, the trunk or a control clone, where no one chat works). Round 6i (H3-D175): `repositoryHash`
    /// (defaulted, last; the refusal's own, passed by its description and by the banner) decides the agent route
    /// (`withAgentRoute`).
    static func autostashText(
        verb: String, subject: String, folder: String? = nil, repositoryHash: String? = nil
    ) -> String {
        let first = "Nucleic didn't \(autostashAction(verb)) in \(subject): git set changes aside there (an autostash) and "
            + "would bring them back by itself, which Nucleic doesn't allow in a repository agents can change."
        let rest = "To end what is in progress without bringing them back, ask the agent of one of this project's chats, "
            + "working in \(autostashPlace(folder)), \(agentCommandLead)`git merge --quit`, or, if a rebase is in "
            + "progress there, \(agentCommandLead)`git rebase --quit`. The changes then stay in the repository's stash "
            + "list, where the agent can show them or bring them back. \(agentSandboxReason) Then try again."
        return withAgentRoute(first + " " + rest, whatHappened: first, repositoryHash: repositoryHash)
    }

    /// Where M16 tells the user to act: "the folder “<name>”", the folder shown as the round's other texts show one
    /// (`folderName(of:)`: its last component only, never the path, in curly quotation marks, every control, format,
    /// separator, private-use or unassigned code point, such as a line break, an escape character or a right-to-left
    /// override, and the quotation marks, a backtick and a backslash written as `\u{XXXX}`, at most 60 code points);
    /// "the repository's folder" when there is none. The folder is a path an agent may have named: it never reaches the
    /// text raw.
    static func autostashPlace(_ folder: String?) -> String {
        guard let folder, !folder.isEmpty else { return "the repository's folder" }
        return "the folder " + folderName(of: folder)
    }

    /// The fixed phrase M16 shows for git's verb of the refused call.
    static func autostashAction(_ verb: String) -> String {
        switch verb {
        case "merge", "pull": return "merge"
        case "commit": return "commit"
        case "rebase": return "rebase"
        default: return "run git"
        }
    }

    /// M17 (delta review 8 (C), section 7 rule 4): the chat's changes are still in its worktree, uncommitted. Round 6e
    /// (review B5, B6): `folder`, when given, is the worktree's folder as ``folderName(of:)`` shows it (the banner passes
    /// the notice's work tree, so two chats of one project read differently); nil keeps the round-6d text.
    static func operationInProgressText(
        _ operation: HostGitPendingOperation, occasion: HostGitCommitOccasion, subject: String, folder: String? = nil
    ) -> String {
        let verb = operation.rawValue
        let place = folder.map { " (the folder \($0))" } ?? ""
        // Round 6g (H3-D142): advice for the agent names no command.
        return "Nucleic didn't commit this chat's work in \(subject): a \(verb) is unfinished in the chat's "
            + "worktree\(place). The chat's changes are still in its worktree, uncommitted; nothing was lost. Ask the "
            + "agent to finish or abort the \(verb), then \(nextStep(occasion))."
    }

    /// M17's closing words: what the user does once the worktree is fit to commit in again.
    static func nextStep(_ occasion: HostGitCommitOccasion) -> String {
        switch occasion {
        case .turnEnd: return "send the chat its next message; Nucleic commits at the end of that turn"
        case .ship: return "ship again"
        case .promote: return "promote again"
        case .snapshot: return "try again"
        }
    }

    /// M17b (round 6e, review B1): the worktree the app was about to commit in is not on the branch the app's records
    /// expect (an agent re-pointed or switched its HEAD), so nothing was committed and no branch moved. `folder` as
    /// ``folderName(of:)`` shows it; `state`, when given (the refusal's own text, `HostGitUnexpectedHead`), says what HEAD
    /// is and what was expected, names shown by ``shownName(_:limit:)``; the banner has neither branch name (the notice
    /// carries none).
    static func unexpectedHeadText(
        occasion: HostGitCommitOccasion, subject: String, folder: String? = nil, state: String? = nil
    ) -> String {
        let place = folder.map { " (the folder \($0))" } ?? ""
        let detail = state.map { ": \($0)" } ?? ""
        // Round 6g (H3-D142): advice for the agent names no command.
        return "Nucleic didn't commit in \(subject): the worktree it was about to commit in\(place) is not on the branch "
            + "Nucleic expects for it\(detail). Nothing was committed and no branch moved; changes in that worktree are "
            + "still there, uncommitted. If an agent switched it, ask the agent to switch back to the expected branch, "
            + "then \(nextStep(occasion))."
    }

    /// M17c (round 6g, review RD, RD6f-4; H3-D143): a porcelain call the app ran finished, but HEAD (or the expected
    /// branch) was found wrong AFTER it, so git may have changed another branch; nothing is undone. `folder` and `state`
    /// as in ``unexpectedHeadText(occasion:subject:folder:state:)``; the banner (verb `branch-after`) has neither branch
    /// name.
    /// Round 6h (review Z, Z6g-19): two causes. `branchMoved` false: HEAD no longer named the branch (it was changed while
    /// git ran); true: HEAD named the branch but the branch failed the site's rule (it was moved while git ran). The
    /// sentence on the recovery list only when `journaled` (the refused operation is a journaled ship).
    static func unexpectedHeadAfterCallText(
        occasion: HostGitCommitOccasion, subject: String, folder: String? = nil, state: String? = nil,
        branchMoved: Bool = false, journaled: Bool = false
    ) -> String {
        let place = folder.map { " (the folder \($0))" } ?? ""
        let detail = state.map { ": \($0)" } ?? ""
        let cause = branchMoved
            ? "Nucleic's git call in \(subject) finished, but the branch it worked on in the worktree\(place) doesn't "
                + "hold what Nucleic expected\(detail): the branch was moved while git ran, so Nucleic can't confirm what "
                + "git changed."
            : "Nucleic's git call in \(subject) finished, but the worktree it ran in\(place) was not on the branch "
                + "Nucleic expected when it did\(detail): its HEAD was changed while git ran, so git may have changed "
                + "another branch."
        // Round 6i (M17c', T6h-11): a promotion is named as one (promotions now refresh the list); (T6h-8) the branches
        // are shown by the agent, not checked by the user with no safe means.
        let listed: String
        if journaled {
            listed = occasion == .promote
                ? " This promotion stays in the list of interrupted git operations until you acknowledge it."
                : " This ship stays in the list of interrupted git operations until you acknowledge it."
        } else {
            listed = ""
        }
        return cause + " Nucleic didn't undo anything, because undoing could discard work." + listed
            + " Ask the agent of one of this project's chats to show you that repository's branches, then "
            + "\(nextStep(occasion))."
    }

    /// M47 (round 6g, review RD, RD6f-9 c; H3-D141 revised): appended after one space to a set-up's failure text when the
    /// caller could not confirm that a folder left at the destination was the one its own set-up made. `path` is shown
    /// in curly quotation marks as given (the caller's own destination, not a name an agent chose).
    /// Round 6h (review X, X6g-6 c): true also when the empty placeholder of a clone stays; Trash, not "delete".
    static func setupLeftoverKeptText(path: String) -> String {
        "Nucleic left \u{201C}\(path)\u{201D} in place: it couldn't confirm that it holds only what this set-up made, or "
            + "couldn't remove it. Check it, and move it to the Trash if you don't need it."
    }

    /// Round 6g (review RA, RA6f-1, RA6f-3; H3-D124 revised): the git-style stderr of a staged set-up whose move into
    /// place failed for a reason other than something at the destination (a plain failure: no record, no quarantine).
    /// Round 6h (review X, X6g-6 c): says only what is true when the empty placeholder stays at the destination.
    static func setupMoveFailedStderr(verb: HostGitSetupVerb, code: Int32) -> String {
        "fatal: Nucleic couldn't move the finished \(verb.rawValue) into place (\(String(cString: strerror(code)))); "
            + "its copy was removed\n"
    }

    /// Round 6h (H3-D164; review X, X6g-6): the stderr of a staged set-up whose destination could not be reserved (M54).
    static func setupReserveFailedStderr(verb: HostGitSetupVerb, code: Int32) -> String {
        "fatal: Nucleic couldn't create the destination folder for the \(verb.rawValue) "
            + "(\(String(cString: strerror(code)))); nothing was downloaded\n"
    }

    /// Round 6h (H3-D159): the words right before every git command a text gives for a chat's agent. The generic text test
    /// accepts a backticked span that starts with `git` only right after them.
    static let agentCommandLead = "to run this in its sandbox: "
    /// Round 6h (H3-D159): the sentence after every agent command. Round 6i (M67, T6h-3): the round-6h sentence ("nothing
    /// on your Mac is at stake") was false: the project's folder and `.git` are mounted read-write, and for a project
    /// whose chats run on the Mac there is no sandbox (there the route is withheld, `withAgentRoute`).
    static let agentSandboxReason = "The agent runs it inside the project's sandbox, not with your rights, so the "
        + "repository's settings and hooks can't start programs on your Mac; what it changes in the repository changes "
        + "the project's folder on your Mac too."
    /// Round 6h (H3-D159): the Finder step for removing one link.
    static let finderTrashLink =
        "in Finder, move the link itself to the Trash (Finder moves a link, not the folder it points to)"
    /// Round 6h (H3-D159): how to see `.git` and `.nucleic` in Finder.
    static let finderShowHidden = "in Finder, press Shift-Command-Period to see hidden items such as `.git`"
    // Round 6h (H3-D159): M50 (`terminalCaution`) is deleted; no text sends the user to a terminal.

    /// A worktree's folder as a text shows it (round 6e, review B5): its last path component only (never the path),
    /// through ``shownName(_:limit:)``.
    static func folderName(of workTree: String) -> String {
        shownName(HostPathBytes.lastComponent(workTree))
    }

    /// A name an agent may have chosen (a folder, a branch), as a text shows it: in curly quotation marks, every control,
    /// format, separator, private-use or unassigned code point (line breaks, bidirectional overrides, zero-width marks)
    /// and the characters that could close the quotation or a code span (`“`, `”`, a backtick, a backslash) written as
    /// `\u{XXXX}`, at most `limit` code points of the name (then `…`).
    static func shownName(_ name: String, limit: Int = 60) -> String {
        var out = String.UnicodeScalarView()
        var count = 0
        var cut = false
        for scalar in name.unicodeScalars {
            if count >= limit {
                cut = true
                break
            }
            count += 1
            let category = scalar.properties.generalCategory
            let hidden: Bool
            switch category {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate,
                 .spaceSeparator:
                hidden = scalar != " "
            default:
                hidden = scalar == "\u{201C}" || scalar == "\u{201D}" || scalar == "`" || scalar == "\\"
            }
            if hidden {
                out.append(contentsOf: "\\u{\(String(scalar.value, radix: 16, uppercase: true))}".unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return "\u{201C}" + String(out) + (cut ? "\u{2026}" : "") + "\u{201D}"
    }

    /// M11 for an unknown extension, named (T6). `name` shown only in the checked form.
    static func unknownExtensionText(name: String?, subject: String) -> String {
        // Round 6e (review A2, S5-3): the builder refuses a declared `extensions.refStorage` other than `files` inside a
        // root as the extension `refstorage`; the resolver refuses every repository that holds a `reftable` entry
        // (`.reftable`, M15). What reaches this name is one that declares the format and holds none: M15's text too
        // (`git refs migrate`), not "until an update supports it", which was wrong for it.
        if let name, name.utf8.map({ $0 >= 0x41 && $0 <= 0x5A ? $0 + 0x20 : $0 }).elementsEqual("refstorage".utf8) {
            return HostGitLocationRefusal.reftable.text(subject: subject)
        }
        let shown = name.flatMap { Self.checked($0) }
        let named = shown.map { "the git extension `\($0)`, which" } ?? "a git extension"
        let which = shown == nil ? " that" : ""
        return "Nucleic paused git in \(subject): it uses \(named)\(which) this version of Nucleic doesn't support, so "
            + "Nucleic runs no git in this project until an update supports it. Your own git is unaffected."
    }

    /// M28 (T10): a `git:` remote. `remoteName` shown only as 1 to 40 ASCII letters, digits, `.`, `_` and `-`, not
    /// starting with `-`.
    static func gitProtocolRemoteText(remoteName: String?) -> String {
        let remote = remoteName.flatMap { Self.plainRemoteName($0) }.map { "the remote “\($0)”" } ?? "this remote"
        // Round 6h (H3-D159): the safe alternative only.
        return "Nucleic doesn't fetch from or push to \(remote): its URL starts with `git:`, git's own protocol, which is "
            + "unencrypted and unauthenticated. Use an https or ssh address for it in the project's Remotes settings."
    }

    /// M29 (delta review 9 F1). `subject` names the project ("this project" in a description).
    static func linkedFolderText(_ step: HostGitLinkedFolderStep, subject: String) -> String {
        switch step {
        case .worktree:
            return "Nucleic didn't create this chat's worktree: the folder where \(subject) keeps its worktrees (by "
                + "default the `worktrees` folder inside `.nucleic` in the project) is reached through a link inside "
                + "the project, so the worktree would land somewhere else. Remove the link (\(finderTrashLink); "
                + "\(finderShowHidden)), or choose another worktree folder in the project's settings."
        case .chatStart:
            return "Nucleic didn't start this chat: a folder it was about to give the chat's container (the folder where "
                + "\(subject) keeps its worktrees, by default the `worktrees` folder inside `.nucleic` in the project) is "
                + "reached through a link inside the project, so the container would get a folder somewhere else. "
                + "Remove the link (\(finderTrashLink); \(finderShowHidden)), or choose another worktree folder in the "
                + "project's settings."
        case .removal:
            // Round 6e (review B8): the refusal stays (a link the user made cannot be told from an agent's); the text
            // gives the way out, which a new worktree folder in the settings is not (existing chats stay where they are).
            // Round 6h (RA-3): Finder steps on the link only; never move the folder it points to into the project.
            return "Nucleic didn't remove this chat's worktree: the folder where \(subject) keeps its worktrees (by "
                + "default the `worktrees` folder inside `.nucleic` in the project) is reached through a link inside the "
                + "project, and Nucleic can't tell a link you made from one an agent made. To remove the chat, remove "
                + "the link (\(finderTrashLink); \(finderShowHidden)), then remove the chat again. Don't move the folder "
                + "the link points to into the project: an agent may have chosen it."
        case .restore:
            // Round 6i (T6h-10): Finder refuses a folder named `.nucleic`; `WorktreeFolders.prepare` makes the missing
            // folder itself, so the user only moves the link to the Trash.
            return "Nucleic didn't restore this chat's worktree: the folder where \(subject) keeps its worktrees (by "
                + "default the `worktrees` folder inside `.nucleic` in the project) is reached through a link inside the "
                + "project, so the worktree would land somewhere else. Move that link to the Trash (\(finderTrashLink); "
                + "\(finderShowHidden)), then open the chat again: Nucleic makes the folder itself."
        case .trunk:
            // Round 6i (T6h-10): as above.
            return "Nucleic didn't set up the shared working copy of \(subject) (the `trunk` folder inside `.nucleic` in "
                + "the project): the `.nucleic` folder is reached through a link inside the project, so the working copy "
                + "would land somewhere else. Move that link to the Trash (\(finderTrashLink); \(finderShowHidden)), then "
                + "try again: Nucleic makes a new `.nucleic` folder itself."
        case .promotion:
            return "Nucleic didn't promote in \(subject): the folder where it builds promotions (the `promotions` folder "
                + "inside `.nucleic` in the project) is reached through a link inside the project, so the promotion "
                + "would be built somewhere else. Replace the link with a real folder, then promote again."
        }
    }

    /// M31 (delta review 7 F2, F4). No subject: the folder has no project yet, or is a new one. Round 6e (review A1,
    /// S3-3): `beforeSpawn` (the check right before the spawn found the change; git never ran) has its own wording (M31b);
    /// the after-call wording is unchanged.
    static func setupDestinationReplacedText(_ verb: HostGitSetupVerb, beforeSpawn: Bool = false) -> String {
        if beforeSpawn {
            let what: String
            switch verb {
            case .initialise: what = "set up the repository: a folder on the way to it"
            case .clone: what = "make the clone: a folder on the way to its destination"
            }
            return "Nucleic didn't \(what) was replaced before git started, and it lies inside a folder agents can "
                + "change, so git would have written somewhere else. Git didn't run, but Nucleic runs no git there until "
                + "you restart it. Check that folder and the folders around it, then restart Nucleic and try again."
        }
        let what: String
        switch verb {
        case .initialise: what = "the repository it just set up: its folder"
        case .clone: what = "the clone it just made: the destination folder"
        }
        return "Nucleic didn't use \(what) was replaced while git ran, and it lies inside a folder agents can change, "
            + "so git may have written somewhere else. Nucleic runs no git there until you restart it. Check that "
            + "folder and the folders around it, then restart Nucleic and try again."
    }

    /// The `setupReplaced` notice's detail for the before-spawn case (M31b); nil for the after-call case.
    static let setupBeforeSpawnDetail = "before-spawn"

    /// A remote name as a text shows it (the banner's rule): 1 to 40 ASCII letters, digits, `.`, `_` and `-`, not starting
    /// with `-`; nil otherwise.
    static func plainRemoteName(_ text: String) -> String? {
        guard !text.isEmpty, text.unicodeScalars.count <= 40, text.utf8.first != 0x2D else { return nil }
        let plain = text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x2D: return true
            default: return false
            }
        }
        return plain ? text : nil
    }

    /// `text` when it is 1 to 40 characters of ASCII letters, digits, `-` and spaces (section 3.10, H3-D119); nil otherwise.
    private static func checked(_ text: String) -> String? {
        guard !text.isEmpty, text.unicodeScalars.count <= 40 else { return nil }
        let allowed = text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x20: return true   // digits, letters, `-`, space
            default: return false
            }
        }
        return allowed ? text : nil
    }
    /// H3-D122: forwards to `description`, so a path that reads `localizedDescription` shows the same text. Written with this
    /// body by wave 0's touch-up of the stubs (it is not a stub); part A writes `description`.
    var errorDescription: String? { description }
}

/// Round 6j (H3-D196, M91; T6i-4, Z6i-3): the chat's branch moved after the ship read it (its agent may have committed
/// meanwhile), so the ship stopped BEFORE the rebase: no git call ran, nothing was rebased or merged, nothing needs
/// acknowledging. Thrown by `GitWorktreeManager`'s rebase arm in place of the after-call `HostGitUnexpectedHead`, whose
/// words ("git finished", "moved while git ran") were false for it.
struct HostGitChatBranchMoved: Error, CustomStringConvertible, LocalizedError, Sendable, Equatable {
    init() {}

    var description: String { Self.text }
    var errorDescription: String? { description }

    /// M91.
    static let text = "Nucleic didn't ship this chat's work: its branch changed after Nucleic read it (its agent may have "
        + "committed meanwhile), so Nucleic didn't rebase it. Nothing was rebased or merged. Ship again when the chat is "
        + "ready."
}

/// Section 3.10.
struct HostGitNotice: Sendable, Equatable {
    enum Kind: String, Sendable, Equatable, CaseIterable {
        case configRefused, locationRefused, localRemote, identityChanged, lfsMissing, unsupportedLayout
        case indexRefused        // M10, part K0
        case profileUnavailable  // M11
        case repositoryFilter    // M12
        case excludesOutside     // M11b
        case partialClone        // M13
        case stashGitlink        // M14
        /// Round 5a, an addition after the freeze: the merge gate's notice (M14b); see `HostGitRefusal.mergeWithGitlink`.
        case mergeGitlink
        // Round 6d. Texts: `HostGitNoticeTexts` (HostGitNotices.swift); repetition: `HostGitNotice.Kind.repetition`.
        /// M16: `HostGitRefusal.autostashPresent`; `verb` the refused call's verb.
        case autostashPresent
        /// M17: `HostGitRefusal.operationInProgress`; `detail` the `HostGitCommitOccasion`, `verb` the
        /// `HostGitPendingOperation` (git's verb).
        case operationInProgress
        /// M18 (T8): the app's git did not run the repository's hooks (detail `repository`) or the user's global
        /// `core.hooksPath` (detail `global`); `verb` `commit` or `push`. Once per repository and app run.
        case hooksSkipped
        /// M19 (T9): the repository's own signing key or program was not used; the commit was made unsigned (detail
        /// `unsigned`) or with the user's global key (detail `global-key`). Once per repository and app run.
        case signingSkipped
        /// M20 (H2-3): the user's global git config is reached through a link into an agent-writable root and was not read.
        /// `commonDirectory` the enclosing project's, when known. Once per app run.
        case globalConfigIgnored
        /// M28 (T10): a fetch or push to a `git:` remote; `detail` the remote name.
        case gitProtocolRemote
        /// M29: `HostGitRefusal.linkedFolder`; `detail` the `HostGitLinkedFolderStep`.
        case linkedFolder
        /// M31: `HostGitRefusal.setupDestinationReplaced`; `verb` `init` or `clone`; detail `before-spawn`
        /// (`HostGitRefusal.setupBeforeSpawnDetail`, round 6e: M31b, git never ran) or nil (found after the call).
        case setupReplaced
        /// M32 (delta review 7 F3): an interrupted update of the index was finished (detail `completed`) or undone (detail
        /// `rolled-back`) at launch. One line, low priority.
        case indexRecovered
        /// M117 (round SB1): the operating-system confinement cannot protect a project; `detail` the
        /// `HostGitConfinementUnavailable` raw value. Once per repository and app run.
        case confinementUnavailable
        /// M118 (round SB1, interim wording): the confinement stopped a write outside the project; `detail` nil.
        case confinedRefusal
    }

    let kind: Kind
    let commonDirectory: String?
    let workTree: String?
    let redactedKeys: [String]
    let verb: String
    /// A version ("2.54.1"), a remote or filter name, or a fixed code (`HostGitLocationRefusal.detailCode`,
    /// `HostGitProfileFailure.detailCode`, `HostGitCommitOccasion`, `HostGitLinkedFolderStep`, and the codes the kinds'
    /// comments list); never a path, URL or value.
    let detail: String?
}

/// Round 6i (H3-D181; review T, T6h-7): `GitError` describes itself without its argv. Every banner built as `"\(error)"`
/// (push, pull, branch, merge, remote and End Rebase failures) showed Swift's dump, `commandFailed(command: "git push …",
/// status: 1, stderr: "…")`, which names a git command in a text the user reads. `description` (M83) labels git's own words
/// and bounds them (`HostGitRefusal.gitWordsLabel`) and names no command, path or ref: the banners name the place
/// themselves ("Push failed: git reported: “…”"). `debugDescription` keeps the full dump for logs and test output
/// (`String(reflecting:)`). Declared in GitRunner.swift; this extension is the host-git texts' (6i-W0's file).
extension GitError: CustomStringConvertible, CustomDebugStringConvertible, LocalizedError {
    /// M83.
    public var description: String {
        switch self {
        case .commandFailed(_, let status, let stderr):
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty
                ? "git stopped with status \(status) and gave no reason" : HostGitRefusal.gitWordsLabel(trimmed)
        case .timedOut:
            return "git didn't finish in time"
        case .spawnFailed:
            return "git couldn't be started"
        case .notAGitRepo:
            return "this folder is not a git repository"
        case .baseResolutionFailed(_, let stderr):
            return "git couldn't find the base: " + HostGitRefusal.gitWordsLabel(stderr)
        case .dirtyTree:
            return "the folder has uncommitted changes"
        case .worktreeExists:
            return "a worktree already exists there"
        }
    }

    /// The dump Swift printed for the enum before this extension (`String(describing:)` of the case with its labelled
    /// values; strings quoted and escaped as Swift's debug form writes them), for logs and test output only.
    public var debugDescription: String {
        switch self {
        case .spawnFailed(let detail):
            return "spawnFailed(\(String(reflecting: detail)))"
        case .commandFailed(let command, let status, let stderr):
            return "commandFailed(command: \(String(reflecting: command)), status: \(status), stderr: "
                + "\(String(reflecting: stderr)))"
        case .timedOut(let command, let seconds):
            return "timedOut(command: \(String(reflecting: command)), seconds: \(seconds))"
        case .notAGitRepo(let path):
            return "notAGitRepo(\(String(reflecting: path)))"
        case .baseResolutionFailed(let ref, let stderr):
            return "baseResolutionFailed(ref: \(String(reflecting: ref)), stderr: \(String(reflecting: stderr)))"
        case .dirtyTree(let path):
            return "dirtyTree(path: \(String(reflecting: path)))"
        case .worktreeExists(let path):
            return "worktreeExists(path: \(String(reflecting: path)))"
        }
    }

    /// `description`, so `localizedDescription` shows the same text.
    public var errorDescription: String? { description }
}
