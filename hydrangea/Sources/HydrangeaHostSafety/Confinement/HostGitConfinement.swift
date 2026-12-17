import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(os)
import os
#endif
#if os(macOS)
import Security
#endif
import Synchronization

/// The decision core of the host-git confinement (round SB1): which calls run under the operating system's file
/// confinement, with which writable roots and read allowances, and how the helper is put in front of git.
///
/// Pure except for the file facts it reads (`realpath`, `lstat`, `pathconf`, through `HostGitConfinementFileFacts`).
/// It never writes a file and never logs a path. The rule texts themselves live only in the helper; this module hands
/// the helper the 43 values as `KEY=VALUE` arguments, which the helper passes to the confinement as PARAMETERS (data),
/// never spliced into a rule text. So no path needs escaping here: a value is refused when it could not be a parameter
/// (empty, relative, over 1024 bytes, holding a newline or a NUL, or resolving to bytes that are not UTF-8), and passed
/// byte for byte otherwise, quotes, parentheses and semicolons included.
///
/// Order of time (what a hostile process could swap, and why it does not matter): `decide` resolves every path once
/// (`realpath`) and the plan carries only the resolved bytes; nothing after `decide` re-reads a path to make a decision.
/// The confinement compares each later access of git, at the moment of that access, with those resolved values, so a
/// link swapped in after `decide` is judged by the kernel against the frozen rules: it can make a write fail, never
/// succeed outside them. The area and the host's data folder lie outside every agent-writable root (checked when the
/// area is leased and again here), so no agent can swap them.
@_spi(HostSafety) public enum HostGitConfinement {
    /// Protocol 1 of the helper's command line.
    static let protocolVersion = "1"
    /// At most this many writable roots (`RW0`…`RW7`).
    static let maximumRoots = 8
    static let maximumPrograms = 8
    static let maximumReads = 8
    static let maximumSigningReads = 4
    /// The longest value the helper accepts, in bytes.
    static let maximumValueBytes = 1024

    /// The read-denied prefixes of the helper's class texts L, G, K and S (kept in step with them; the module uses them
    /// only to decide which program folders need a read slot and whether the self-test's read control applies).
    static let readDeniedPrefixes = [
        "/Users", "/Volumes", "/private/var/folders", "/private/tmp", "/private/var/root", "/Library/Keychains",
    ]

    // MARK: decide

    /// The decision for one call (freeze (b.2)): the switch, the caller's predicate, the state, the area, then the plan.
    @_spi(HostSafety) public static func decide(
        _ request: HostGitConfinementRequest, status: HostGitConfinementStatus
    ) -> HostGitConfinementDecision {
        guard request.switchOn else { return .off }
        guard request.governed else { return .notGoverned }
        switch status {
        case .available:
            break
        case .pending:
            return .unavailable(.selfTestPending)
        case .unavailable(let reason):
            return .unavailable(reason)
        }
        // An area that was already released may be serving another call: never two calls in one area.
        guard let area = request.area, !area.released.load(ordering: .acquiring) else {
            return .unavailable(.scratchUnavailable)
        }
        switch HostGitConfinementPlanner(request: request, area: area, facts: .current).plan() {
        case .success(let plan):
            return .confined(plan)
        case .failure(let refusal):
            return .unavailable(refusal.reason)
        }
    }

    /// The class of a call kind (rule 5).
    static func profileClass(for kind: HostGitConfinementCallKind) -> HostGitConfinementClass {
        switch kind {
        case .local: return .local
        case .signing: return .signing
        case .network: return .network
        case .configCopy: return .configCopy
        case .initialise: return .initialise
        case .clone: return .clone
        }
    }

    // MARK: wrap

    /// The helper's command line around the call: `<helper> 1 <CLASS>[+] <43 × KEY=VALUE> -- <executable> <arguments…>`,
    /// `TMPDIR` = `<area>/tmp`, and no `DYLD_*` variable. `arguments` excludes argv[0], as the returned `arguments` do (47
    /// prefix tokens, with or without `+`).
    ///
    /// The class letter carries `+` exactly when `HostGitConfinementState.compiledProfile(for:)` handed out a compiled
    /// profile for this plan (fix round 1, review R1-L2): the helper reads descriptor 4 only when announced so, and the
    /// host passes that profile on descriptor 4 (`addHelperPipes`). Call `compiledProfile` before `wrap`; a mismatch
    /// either way only makes the helper compile the text itself (still confined).
    @_spi(HostSafety) public static func wrap(
        executable: String, arguments: [String], environment: [String: String], plan: HostGitConfinementPlan,
        helperPath: String
    ) -> (executable: String, arguments: [String], environment: [String: String]) {
        // No `DYLD_*` variable reaches the helper (review note N3): a development build of the helper is ad-hoc signed and
        // would honour one (a release build has the hardened runtime and ignores them); git needs none.
        var wrappedEnvironment = environment.filter { !$0.key.hasPrefix("DYLD_") }
        wrappedEnvironment["TMPDIR"] = plan.scratchPath + "/tmp"
        let wrapped = [protocolVersion, classArgument(plan.profileClass, announcesProfile: plan.delivery.isDelivered)]
            + plan.tokens + ["--", executable] + arguments
        return (helperPath, wrapped, wrappedEnvironment)
    }

    /// The helper's class argument: the letter, then `+` when a compiled profile is announced on descriptor 4.
    static func classArgument(_ profileClass: HostGitConfinementClass, announcesProfile: Bool) -> String {
        profileClass.rawValue + (announcesProfile ? "+" : "")
    }

    /// The git command line inside a wrapped one (after `--` and the executable), or nil when `arguments` is not a
    /// wrapped command line. A test seam.
    static func unwrapped(_ arguments: [String]) -> [String]? {
        let prefix = 2 + HostGitConfinementKey.all.count
        guard arguments.count >= prefix + 2, arguments[0] == protocolVersion, arguments[prefix] == "--" else {
            return nil
        }
        return Array(arguments[(prefix + 2)...])
    }

    // MARK: the helper

    /// The helper `name` in the folder of the executable `besideExecutable` (the host passes its main executable's URL),
    /// checked: the name is one plain component; the folder and the helper are owned by this user or root and writable
    /// by nobody else; the helper is a regular file (no link) with its owner's execute bit; and, when this process is
    /// signed with a team identifier (macOS), the helper's signature is valid for that team (checked once per launch).
    /// Returns the resolved path, or nil.
    @_spi(HostSafety) public static func helperPath(named name: String, besideExecutable: URL) -> String? {
        guard HostGitConfinementPaths.isPlainName(name) else { return nil }
        let folder = besideExecutable.deletingLastPathComponent().path
        guard HostGitConfinementPaths.isValidValue(folder),
              let resolvedFolder = HostGitConfinementFileFacts.live.realpath(folder),
              HostGitConfinementPaths.isTrustedEntry(resolvedFolder, directory: true)
        else { return nil }
        let candidate = resolvedFolder == "/" ? "/" + name : resolvedFolder + "/" + name
        guard HostGitConfinementPaths.isTrustedEntry(candidate, directory: false) else { return nil }
        #if os(macOS)
        guard HostGitConfinementSignature.matchesOwnTeam(candidate) else { return nil }
        #endif
        return candidate
    }

    #if os(macOS)
    /// Adds the helper's two descriptors to the host's spawn file actions: the status pipe's write end as descriptor 3,
    /// and, when the host hands the helper a compiled profile, the profile pipe's read end as descriptor 4; without one,
    /// descriptor 4 is `/dev/null` (fix round 1, R1-L2: whatever the host's process had there never reaches the helper,
    /// even from a spawn without `POSIX_SPAWN_CLOEXEC_DEFAULT`). Returns 0 or an `errno` value (`EBADF` for a negative
    /// descriptor, `EINVAL` when the profile end is 3 or equals the status end: the first `dup2` would overwrite it). A
    /// descriptor that already is 3 (or 4) is inherited as it is.
    @_spi(HostSafety) public static func addHelperPipes(
        to actions: inout posix_spawn_file_actions_t?, statusWriteEnd: Int32, profileReadEnd: Int32?
    ) -> Int32 {
        guard statusWriteEnd >= 0 else { return EBADF }
        if let profileReadEnd {
            guard profileReadEnd >= 0 else { return EBADF }
            guard profileReadEnd != 3, profileReadEnd != statusWriteEnd else { return EINVAL }
        }
        var code = statusWriteEnd == 3
            ? posix_spawn_file_actions_addinherit_np(&actions, 3)
            : posix_spawn_file_actions_adddup2(&actions, statusWriteEnd, 3)
        guard code == 0 else { return code }
        if let profileReadEnd {
            code = profileReadEnd == 4
                ? posix_spawn_file_actions_addinherit_np(&actions, 4)
                : posix_spawn_file_actions_adddup2(&actions, profileReadEnd, 4)
        } else {
            code = posix_spawn_file_actions_addopen(&actions, 4, "/dev/null", O_RDONLY, 0)
        }
        return code
    }
    #endif
}

/// The 43 parameter keys of protocol 1, in the order the module writes them (the helper accepts any order, each once).
enum HostGitConfinementKey {
    static let writableRoots = (0..<8).map { "RW\($0)" }
    static let programs = (0..<8).map { "PROG\($0)" }
    static let reads = (0..<8).map { "READ\($0)" }
    static let signingReads = (0..<4).map { "SIGNR\($0)" }
    static let signingWrites = ["SIGNW0", "SIGNW1"]
    static let knownHosts = (0..<4).map { "KNOWN\($0)" }

    static let all: [String] = writableRoots
        + ["SCRATCH", "INDEX", "INDEXLOCK", "PROFILE", "GITPREFIX", "WORKDIR"]
        + programs + reads + signingReads + signingWrites + knownHosts
        + ["COPY", "COPYLOCK", "STAGE"]

    /// The position of `SCRATCH` in `all`.
    static let scratchIndex = 8
}

/// The file facts `decide` and `classify` read: `realpath`, `lstat` and `pathconf(_PC_CASE_SENSITIVE)`. Internal: an
/// injectable `realpath` reachable from outside would be another way to hand the core any roots. Tests set
/// `$testFileFacts`.
struct HostGitConfinementFileFacts: Sendable {
    enum Kind: Sendable, Equatable {
        case missing, regular, directory, link, other
    }

    /// The resolved path, or nil (it does not resolve, or its bytes are not UTF-8, or it holds a newline).
    var realpath: @Sendable (String) -> String?
    /// What `lstat` sees (no link followed); nil on an error other than a missing entry.
    var kind: @Sendable (String) -> Kind?
    /// `pathconf(_PC_CASE_SENSITIVE)`: true, false, or nil (unknown: an error, or a platform without the question).
    var caseSensitive: @Sendable (String) -> Bool?

    @TaskLocal static var testFileFacts: HostGitConfinementFileFacts?

    static var current: HostGitConfinementFileFacts { testFileFacts ?? live }

    static let live = HostGitConfinementFileFacts(
        realpath: { path in
            guard HostGitConfinementPaths.isValidValue(path), let resolved = systemRealpath(path) else {
                return nil
            }
            defer { free(resolved) }
            guard let text = String(validatingCString: resolved), HostGitConfinementPaths.isValidValue(text) else {
                return nil
            }
            return text
        },
        kind: { path in
            guard HostGitConfinementPaths.isValidValue(path) else { return nil }
            var info = stat()
            guard lstat(path, &info) == 0 else {
                return errno == ENOENT || errno == ENOTDIR ? .missing : nil
            }
            switch info.st_mode & S_IFMT {
            case S_IFREG: return .regular
            case S_IFDIR: return .directory
            case S_IFLNK: return .link
            default: return .other
            }
        },
        caseSensitive: { path in
            #if canImport(Darwin)
            guard HostGitConfinementPaths.isValidValue(path) else { return nil }
            let answer = pathconf(path, _PC_CASE_SENSITIVE)
            if answer == 1 { return true }
            if answer == 0 { return false }
            return nil
            #else
            _ = path
            return nil
            #endif
        })
}

/// `realpath(3)` with a buffer the caller frees (file scope: inside the facts type the name is a member).
private func systemRealpath(_ path: String) -> UnsafeMutablePointer<CChar>? {
    realpath(path, nil)
}

/// Byte-level path rules shared by the planner, the classifier and the pool.
enum HostGitConfinementPaths {
    static let slash = UInt8(ascii: "/")

    /// A value the helper accepts as a parameter: absolute, 1 to 1024 bytes, no newline, no NUL.
    static func isValidValue(_ path: String) -> Bool {
        let bytes = path.utf8
        guard let first = bytes.first, first == slash, bytes.count <= HostGitConfinement.maximumValueBytes else {
            return false
        }
        return !bytes.contains(UInt8(ascii: "\n")) && !bytes.contains(0)
    }

    /// A valid value that is also normalised as the helper requires (SB1-H): no empty, `.` or `..` component (so no
    /// `//`, no trailing `/`), and not `/` alone.
    static func isNormalisedValue(_ path: String) -> Bool {
        guard isValidValue(path) else { return false }
        let components = Array(path.utf8).split(separator: slash, omittingEmptySubsequences: false).dropFirst()
        return !components.isEmpty && components.allSatisfy { component in
            !component.isEmpty && !component.elementsEqual(".".utf8) && !component.elementsEqual("..".utf8)
        }
    }

    /// One plain path component: not empty, not `.` or `..`, no `/`, no NUL, no newline.
    static func isPlainName(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        guard !bytes.isEmpty, name != ".", name != "..", bytes.count <= 255 else { return false }
        return !bytes.contains(slash) && !bytes.contains(0) && !bytes.contains(UInt8(ascii: "\n"))
    }

    /// The containment key of a path: canonical decomposition and lower case, as bytes, so that two spellings a
    /// case- and normalisation-insensitive volume treats as one folder compare equal. Used for every "inside" test;
    /// folding can only make more paths count as inside, which refuses more (a data folder inside a root), drops more
    /// read slots, or merges a writable folder into the policy root that holds it.
    static func folded(_ path: String) -> [UInt8] {
        Array(path.decomposedStringWithCanonicalMapping.lowercased().utf8)
    }

    /// True when `path` is `root` or lies below it, whole components, folded on both sides.
    static func isInside(_ path: String, root: String) -> Bool {
        isInside(folded: folded(path), root: folded(root))
    }

    static func isInside(folded path: [UInt8], root: [UInt8]) -> Bool {
        if root == [slash] { return path.first == slash }
        guard path.starts(with: root) else { return false }
        return path.count == root.count || path[root.count] == slash
    }

    static func isStrictlyInside(_ path: String, root: String) -> Bool {
        let path = folded(path)
        let root = folded(root)
        return path != root && isInside(folded: path, root: root)
    }

    /// The parent folder by bytes (`/a/b` → `/a`, `/a` → `/`); nil for `/`.
    static func parent(_ path: String) -> String? {
        let bytes = Array(path.utf8)
        guard bytes.count > 1, let last = bytes.lastIndex(of: slash) else { return nil }
        return last == 0 ? "/" : String(decoding: bytes[..<last], as: UTF8.self)
    }

    /// The last component by bytes.
    static func lastComponent(_ path: String) -> String {
        let bytes = Array(path.utf8)
        guard let last = bytes.lastIndex(of: slash) else { return path }
        return String(decoding: bytes[(last + 1)...], as: UTF8.self)
    }

    /// `path` resolved; when it does not exist, its parent resolved with the last component appended (a write target
    /// that git creates). Nil when neither resolves, when the entry is a dangling link, or the leaf is not a plain name.
    static func resolveLeaf(_ path: String, facts: HostGitConfinementFileFacts) -> String? {
        guard isValidValue(path) else { return nil }
        if let resolved = facts.realpath(path) { return resolved }
        guard facts.kind(path) == .missing, let parentPath = parent(path) else { return nil }
        let leaf = lastComponent(path)
        guard isPlainName(leaf), let resolvedParent = facts.realpath(parentPath) else { return nil }
        let joined = resolvedParent == "/" ? "/" + leaf : resolvedParent + "/" + leaf
        return isValidValue(joined) ? joined : nil
    }

    /// For the helper's own file and folder: owned by this user or root, writable by nobody else, not a link; the file a
    /// regular file with its owner's execute bit, the folder a folder.
    static func isTrustedEntry(_ path: String, directory: Bool) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        let type = info.st_mode & S_IFMT
        guard directory ? type == S_IFDIR : type == S_IFREG else { return false }
        guard info.st_uid == geteuid() || info.st_uid == 0 else { return false }
        guard info.st_mode & (S_IWGRP | S_IWOTH) == 0 else { return false }
        return directory || info.st_mode & S_IXUSR != 0
    }
}

/// One plan in the making (rules 5 to 9 of freeze (b.2)). Internal; `decide` is its only caller outside tests.
struct HostGitConfinementPlanner {
    struct Refusal: Error, Equatable {
        let reason: HostGitConfinementUnavailable
    }

    let request: HostGitConfinementRequest
    let area: HostGitConfinementArea
    let facts: HostGitConfinementFileFacts

    private typealias Paths = HostGitConfinementPaths

    func plan() -> Result<HostGitConfinementPlan, Refusal> {
        do {
            return .success(try makePlan())
        } catch let refusal as Refusal {
            return .failure(refusal)
        } catch {
            return .failure(Refusal(reason: .unresolvedPath))
        }
    }

    private func refuse(_ reason: HostGitConfinementUnavailable) -> Refusal { Refusal(reason: reason) }

    /// Resolves an input path that must exist; an invalid value or a failed `realpath` refuses with `.unresolvedPath`.
    private func resolved(_ path: String) throws -> String {
        guard Paths.isValidValue(path), let resolved = facts.realpath(path) else { throw refuse(.unresolvedPath) }
        return resolved
    }

    private func makePlan() throws -> HostGitConfinementPlan {
        let profileClass = HostGitConfinement.profileClass(for: request.callKind)
        let staged = profileClass == .initialise || profileClass == .clone

        // The area and the host's data folder, as the pool made them (resolved, link-free).
        let areaPath = area.path
        let hostGit = area.hostGitFolder
        guard Paths.isValidValue(areaPath), Paths.isValidValue(area.freshPath), Paths.isValidValue(hostGit),
              Paths.isStrictlyInside(areaPath, root: hostGit + "/confine"),
              Paths.isStrictlyInside(area.freshPath, root: hostGit + "/confine")
        else { throw refuse(.scratchUnavailable) }
        // A signing call's scratch (and so its TMPDIR) is the lease's fresh folder: no rule set of an earlier call can
        // write it, so a process left over from one cannot swap the buffer git hands the signer. Every other class
        // uses the pooled area, whose compiled profiles are reused.
        let scratch = profileClass == .signing ? area.freshPath : areaPath

        // The policy roots, resolved. A root that does not resolve holds nothing and is skipped. A root that resolves to
        // another place than itself (fix round 1, R1-H1 (ii)) is DROPPED, never followed: the host hands over roots that
        // are already resolved (its trust snapshot lists each root walked link-free and as `realpath` gives it, in the
        // file system's spelling too), so such a root had a link put at its own name, or at a folder inside another root
        // above it, after the host listed it: a program of an earlier call, or an agent, can do that inside a writable
        // root. Folded on both sides: a spelling that differs only in letter case or Unicode normal form is the same
        // folder on the volumes the confinement accepts (rule 7 refuses a case-sensitive one).
        var policy: [String] = []
        var dropped: [String] = []
        for root in request.roots.paths where Paths.isValidValue(root) {
            guard let resolvedRoot = facts.realpath(root) else { continue }
            if Paths.folded(resolvedRoot) == Paths.folded(root) {
                policy.append(resolvedRoot)
            } else {
                dropped.append(root)
            }
        }
        if !dropped.isEmpty { HostGitConfinementLog.record("hostgit.confine.decide dropped-roots=\(dropped.count)") }
        // The data folder must not lie inside an agent-writable root, nor hold one (checked at lease time too).
        if policy.contains(where: { Paths.isInside(hostGit, root: $0) || Paths.isInside($0, root: hostGit) }) {
            throw refuse(.scratchUnavailable)
        }

        // Rule 6: the location's folders, resolved.
        let named: [(LocationRole, String?)] = [
            (.gitDirectory, request.gitDirectory), (.commonDirectory, request.commonDirectory),
            (.workTree, request.workTree),
        ]
        let roles: [(LocationRole, String)] = named.compactMap { role, folder in folder.map { (role, $0) } }
        let givenLocation = roles.map(\.1)
        var resolvedLocation: [String] = []
        for folder in givenLocation { resolvedLocation.append(try resolved(folder)) }
        // A folder named through a dropped root is refused, not followed (R1-H1 (ii)).
        if givenLocation.contains(where: { folder in dropped.contains { Paths.isInside(folder, root: $0) } }) {
            throw refuse(.unresolvedPath)
        }
        let resolvedCommon = try request.commonDirectory.map(resolved)
        let stage = try stageFolder(required: staged)
        // Never one area for two repositories (fix round 1, R1-L1): a located class needs its common directory, and the
        // area must have been leased for it; `init` and `clone` (no repository yet) need an area leased for their stage
        // (`leaseArea(repository: <stage>)`), which the pool makes as a one-off area for that call alone.
        if staged {
            guard let stage, area.repositoryKey == HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: stage)
            else { throw refuse(.scratchUnavailable) }
        } else {
            guard let resolvedCommon else { throw refuse(.locationOutsideRoots) }
            guard area.repositoryKey == HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: resolvedCommon)
            else { throw refuse(.scratchUnavailable) }
        }

        // Read-only inputs that must resolve.
        let profileFolder = try resolved(request.profileFolder)
        let workingDirectory = try resolved(request.workingDirectory)
        let bounds = ReadBounds(dataRoot: Paths.parent(hostGit) ?? hostGit, policy: policy)
        let gitPrefix = try gitPrefix(for: request.gitExecutable, bounds: bounds)

        // The writable roots: the policy roots holding a location folder, and each location folder inside no policy
        // root, bounded (fix round 1, R1-H2: `outsideFolderIsAcceptable`).
        var writable: [String] = []
        if !staged {
            guard !resolvedLocation.isEmpty else { throw refuse(.locationOutsideRoots) }
            var anyInsideAPolicyRoot = false
            for ((role, given), folder) in zip(roles, resolvedLocation) {
                let holding = policy.filter { Paths.isInside(folder, root: $0) }
                if holding.isEmpty {
                    try acceptOutsideFolder(
                        role, given: given, resolved: folder, commonDirectory: resolvedCommon, policy: policy,
                        dataRoot: bounds.dataRoot, profileFolder: profileFolder, gitPrefix: gitPrefix)
                    writable.append(folder)
                } else {
                    anyInsideAPolicyRoot = true
                    writable.append(contentsOf: holding)
                }
            }
            // The consistency check: a governed call none of whose folders lies inside a policy root is refused.
            guard anyInsideAPolicyRoot else { throw refuse(.locationOutsideRoots) }
            writable = Self.outermost(writable)
            guard writable.count <= HostGitConfinement.maximumRoots else { throw refuse(.tooManyRoots) }
        }

        // Write targets (rule 9 and the placement rules of (b.1)).
        guard request.knownHostsFiles.isEmpty else { throw refuse(.writeTargetMisplaced) }
        let index = try indexCopy(writable: writable)
        var copy: String?
        if case .configCopy(let operand) = request.callKind {
            copy = try configCopy(operand)
        }

        // Rule 7: case sensitivity, per call.
        var caseChecked = writable + [profileFolder]
        if let areaParent = Paths.parent(areaPath) { caseChecked.append(areaParent) }
        if let stage { caseChecked.append(facts.kind(stage) == .missing ? (Paths.parent(stage) ?? stage) : stage) }
        for path in caseChecked {
            switch facts.caseSensitive(path) {
            case .some(false): continue
            case .some(true): throw refuse(.caseSensitiveVolume)
            case .none: throw refuse(.caseSensitivityUnknown)
            }
        }

        // Rule 8: reads.
        // A path inside a writable root, the area, the scratch, or any policy root needs no slot ("only when outside
        // every root"). An argument file in `argumentsFolder` (the fresh folder) is a READ literal unless the scratch
        // is that folder (class G).
        let readableAlready = writable + policy + [areaPath, scratch]
        func readableWithoutASlot(_ path: String) -> Bool {
            readableAlready.contains { Paths.isInside(path, root: $0) }
        }
        // Every read SUBPATH a request can name (the exec path, a program folder, a signing folder) is bounded (fix round
        // 1, R1-M3): one that is or holds a home, a read-denied prefix, the data root or a policy root's parent refuses
        // the call (`ReadBounds.widens`): a slot is never wider than the folder that was asked for.
        var programs: [String] = []
        func addProgram(_ folder: String) throws {
            guard HostGitConfinement.readDeniedPrefixes.contains(where: { Paths.isStrictlyInside(folder, root: $0) }),
                  !Paths.isInside(folder, root: gitPrefix), !readableWithoutASlot(folder),
                  !programs.contains(where: { Paths.folded($0) == Paths.folded(folder) })
            else { return }
            guard !bounds.widens(folder) else { throw refuse(.unresolvedPath) }
            programs.append(folder)
        }
        if let execPath = request.gitExecPath {
            guard Paths.isValidValue(execPath) else { throw refuse(.unresolvedPath) }
            if let resolvedExecPath = facts.realpath(execPath), !Paths.isInside(resolvedExecPath, root: gitPrefix) {
                // An exec path outside the git prefix always gets its slot (it need not lie under a denied prefix).
                if !readableWithoutASlot(resolvedExecPath) {
                    guard !bounds.widens(resolvedExecPath) else { throw refuse(.unresolvedPath) }
                    programs.append(resolvedExecPath)
                }
            }
        }
        for folder in request.programFolders {
            guard Paths.isValidValue(folder) else { throw refuse(.unresolvedPath) }
            if let resolvedFolder = facts.realpath(folder) { try addProgram(resolvedFolder) }
        }
        guard programs.count <= HostGitConfinement.maximumPrograms else { throw refuse(.tooManyPaths) }

        var reads: [String] = []
        func addRead(_ file: String) {
            guard !readableWithoutASlot(file), !reads.contains(where: { Paths.folded($0) == Paths.folded(file) })
            else { return }
            reads.append(file)
        }
        for file in request.readFiles {
            guard Paths.isValidValue(file) else { throw refuse(.unresolvedPath) }
            // A file whose folder does not exist is skipped: git gets "no such file", which it ignores.
            if let resolvedFile = Paths.resolveLeaf(file, facts: facts) { addRead(resolvedFile) }
        }
        for file in request.argumentFiles {
            guard Paths.isValidValue(file), facts.kind(file) != .link,
                  let resolvedFile = facts.realpath(file)
            else { throw refuse(.argumentFileOutside) }
            if readableWithoutASlot(resolvedFile) { continue }
            guard facts.kind(resolvedFile) == .regular else { throw refuse(.argumentFileOutside) }
            addRead(resolvedFile)
        }
        if let copy { addRead(copy) }
        guard reads.count <= HostGitConfinement.maximumReads else { throw refuse(.tooManyPaths) }

        var signing: [String] = []
        if profileClass == .signing {
            for folder in request.signingReads {
                guard Paths.isValidValue(folder) else { throw refuse(.unresolvedPath) }
                guard let resolvedFolder = facts.realpath(folder), !readableWithoutASlot(resolvedFolder),
                      !signing.contains(where: { Paths.folded($0) == Paths.folded(resolvedFolder) })
                else { continue }
                guard !bounds.widens(resolvedFolder) else { throw refuse(.unresolvedPath) }
                signing.append(resolvedFolder)
            }
            guard signing.count <= HostGitConfinement.maximumSigningReads else { throw refuse(.tooManyPaths) }
        }

        // The 43 values; every unused slot is the area (never empty).
        func slots(_ paths: [String], _ count: Int) -> [String] {
            paths + Array(repeating: areaPath, count: count - paths.count)
        }
        var values: [String] = []
        values += slots(writable, 8)
        values += [scratch, index?.file ?? areaPath, index?.lock ?? areaPath, profileFolder, gitPrefix, workingDirectory]
        values += slots(programs, 8)
        values += slots(reads, 8)
        values += slots(signing, 4)
        values += slots([], 2)
        values += slots([], 4)
        values += [copy ?? areaPath, copy.map { $0 + ".lock" } ?? areaPath, stage ?? areaPath]
        // Every value as the helper accepts it: valid and normalised (no empty, `.` or `..` component, no trailing `/`,
        // not `/` itself: a root `/` would make every path writable).
        guard values.count == HostGitConfinementKey.all.count, values.allSatisfy(Paths.isNormalisedValue) else {
            throw refuse(.unresolvedPath)
        }

        // What `classify` compares a refused path with: the location's folders as given and as resolved, and the
        // profile folder (git names paths through it: it is the common directory git sees).
        let profileSpellings = [request.profileFolder, profileFolder]
        let spellings = givenLocation + resolvedLocation + profileSpellings
        let markerDirectory = request.gitDirectory != nil || request.commonDirectory != nil
            ? resolvedLocation.first : nil
        return HostGitConfinementPlan(
            profileClass: profileClass, values: values, locationSpellings: spellings,
            markerDirectory: markerDirectory, profileSpellings: profileSpellings)
    }

    /// Outermost kept, nested and repeated dropped (folded), first-seen order otherwise.
    static func outermost(_ paths: [String]) -> [String] {
        var kept: [String] = []
        for (position, path) in paths.enumerated() {
            let insideAnother = paths.enumerated().contains { other in
                other.offset != position
                    && (Paths.isStrictlyInside(path, root: other.element)
                        || (Paths.folded(path) == Paths.folded(other.element) && other.offset < position))
            }
            if !insideAnother { kept.append(path) }
        }
        return kept
    }

    /// `GITPREFIX`: the folder above the one holding the resolved git (`…/usr` for `…/usr/bin/git`). Never `/`, and never
    /// a folder that widens reads (`ReadBounds.widens`: a home, a read-denied prefix, the data root or a policy root's
    /// parent, or a folder holding one): then the folder holding git itself (`~/bin` for `~/bin/git`, fix round 1,
    /// R1-M3: no longer the whole home), or a refusal when that is no better.
    private func gitPrefix(for executable: String, bounds: ReadBounds) throws -> String {
        let resolvedExecutable = try resolved(executable)
        guard let folder = Paths.parent(resolvedExecutable) else { throw refuse(.unresolvedPath) }
        func acceptable(_ candidate: String) -> Bool {
            candidate != "/" && !bounds.widens(candidate)
        }
        if let above = Paths.parent(folder), acceptable(above) { return above }
        guard acceptable(folder) else { throw refuse(.unresolvedPath) }
        return folder
    }

    /// Fix round 1 (review R1-H2): a location folder that lies inside no policy root is granted WRITE as it is, so it is
    /// accepted only in the shapes the host's location resolver produces, and never where a write would reach beyond the
    /// repository. Why each can honestly lie outside every root (the host's `HostGitLocationResolver`):
    /// - the work tree: a linked work tree the user made outside every root for a repository inside one (`<W>/.git` is a
    ///   file naming `<C>/worktrees/<name>`; `pointerFile` accepts it, the back-link checked by `checkShape`);
    /// - the common directory (and with it the git directory `<C>/worktrees/<name>`): a chat work tree inside a root (the
    ///   control base, a worktree base) of a RECORDED project whose repository lies outside every root (a project without
    ///   a sandbox; `pointerFile` requires `C` recorded when the work tree is inside a root);
    /// - a separate git directory (`gitdir:` elsewhere) is accepted by the resolver only when BOTH the work tree and its
    ///   git directory lie outside every root, so such a location is never governed and never reaches here.
    /// So the rule is a shape plus a deny list (a shape alone cannot work: a recorded project's common directory can be
    /// anywhere the user keeps a repository):
    /// 1. the folder resolves to itself (folded): the resolver returns `realpath` forms; a folder named through a link is
    ///    refused rather than followed;
    /// 2. its shape: the git directory is the common directory or `<C>/worktrees/<one plain name>`; the common directory
    ///    is a git directory by git's own test (`HEAD` a regular file, `objects` and `refs` folders, no link followed);
    ///    the work tree holds `.git` (a pointer file or a folder);
    /// 3. it is not, does not hold and does not lie inside the data root; it holds no policy root; it is not a home or a
    ///    volume (`/Users/<x>`, `/Volumes/<x>`) and holds no read-denied prefix; it holds neither the profile folder, the
    ///    git prefix, nor this program's bundle or executable folder.
    /// A refusal is `.locationOutsideRoots`. A location ENTIRELY outside the roots was already refused by the consistency
    /// check; which recorded repository a chat may use stays the resolver's decision (it checks `isRecorded`).
    private func acceptOutsideFolder(
        _ role: LocationRole, given: String, resolved folder: String, commonDirectory: String?, policy: [String],
        dataRoot: String, profileFolder: String, gitPrefix: String
    ) throws {
        let fail = refuse(.locationOutsideRoots)
        // 1. Itself.
        guard Paths.folded(folder) == Paths.folded(given) else { throw fail }
        // 2. A shape the resolver produces.
        func isGitDirectory(_ path: String) -> Bool {
            facts.kind(path + "/HEAD") == .regular && facts.kind(path + "/objects") == .directory
                && facts.kind(path + "/refs") == .directory
        }
        switch role {
        case .gitDirectory:
            guard let commonDirectory else { throw fail }
            let isCommon = Paths.folded(folder) == Paths.folded(commonDirectory)
            let isAdmin = Paths.parent(folder).map { Paths.folded($0) == Paths.folded(commonDirectory + "/worktrees") }
                == true && Paths.isPlainName(Paths.lastComponent(folder))
            guard (isCommon && isGitDirectory(folder)) || isAdmin else { throw fail }
        case .commonDirectory:
            guard isGitDirectory(folder) else { throw fail }
        case .workTree:
            let pointer = facts.kind(folder + "/.git")
            guard pointer == .regular || pointer == .directory else { throw fail }
        }
        // 3. Never where a write reaches beyond the repository.
        func isOrHolds(_ path: String) -> Bool { Paths.isInside(path, root: folder) }
        guard !isOrHolds(dataRoot), !Paths.isInside(folder, root: dataRoot),
              !policy.contains(where: { Paths.isStrictlyInside($0, root: folder) }),
              !ReadBounds.isHomeOrVolume(folder),
              !HostGitConfinement.readDeniedPrefixes.contains(where: isOrHolds),
              !isOrHolds(profileFolder), !isOrHolds(gitPrefix),
              !HostGitConfinement.ownProgramFolders().contains(where: isOrHolds)
        else { throw fail }
    }

    enum LocationRole {
        case gitDirectory, commonDirectory, workTree
    }

    /// `INDEX`/`INDEXLOCK`: a copy directly inside `<data>/host-git/index/` (absent or a regular file, never a link), or
    /// an index inside a writable root (no literal needed); anything else is misplaced.
    private func indexCopy(writable: [String]) throws -> (file: String, lock: String)? {
        guard let indexCopy = request.indexCopy else { return nil }
        guard Paths.isValidValue(indexCopy) else { throw refuse(.unresolvedPath) }
        guard let file = Paths.resolveLeaf(indexCopy, facts: facts) else { throw refuse(.writeTargetMisplaced) }
        if writable.contains(where: { Paths.isInside(file, root: $0) }) { return nil }
        let kind = facts.kind(file)
        guard let folder = Paths.parent(file),
              Paths.folded(folder) == Paths.folded(area.hostGitFolder + "/index"),
              kind == .missing || kind == .regular,
              Paths.isValidValue(file + ".lock")
        else { throw refuse(.writeTargetMisplaced) }
        return (file, file + ".lock")
    }

    /// `STAGE`: strictly inside `<data>/host-git/staging/`; required for `init` and `clone`.
    private func stageFolder(required: Bool) throws -> String? {
        guard let stage = request.stage else {
            if required { throw refuse(.writeTargetMisplaced) }
            return nil
        }
        guard Paths.isValidValue(stage) else { throw refuse(.unresolvedPath) }
        guard let folder = Paths.resolveLeaf(stage, facts: facts),
              Paths.isStrictlyInside(folder, root: area.hostGitFolder + "/staging")
        else { throw refuse(.writeTargetMisplaced) }
        return folder
    }

    /// `COPY`/`COPYLOCK`: a settings copy strictly inside `<data>/host-git/` (absent or a regular file); it is also a read
    /// literal (git reads the copy it writes, F0-4).
    private func configCopy(_ operand: String) throws -> String {
        guard Paths.isValidValue(operand), let file = Paths.resolveLeaf(operand, facts: facts),
              Paths.isStrictlyInside(file, root: area.hostGitFolder),
              !Paths.isInside(file, root: area.hostGitFolder + "/confine"),
              facts.kind(file) == .missing || facts.kind(file) == .regular,
              Paths.isValidValue(file + ".lock")
        else { throw refuse(.writeTargetMisplaced) }
        return file
    }
}

/// Fix round 1 (review R1-M3): how far a read SUBPATH (the git prefix, the exec path, a program folder, a signing folder)
/// may reach. It must not be, nor hold, a home or a volume (`/Users/<x>`, `/Volumes/<x>`), a read-denied prefix, the data
/// root, or the parent of a policy root (the folder that holds a project and its neighbours). Everything else the freeze's
/// design allows stays allowed (a program folder INSIDE the home, `~/tools/bin`, is a slot of its own).
struct ReadBounds {
    let dataRoot: String
    let policy: [String]

    private typealias Paths = HostGitConfinementPaths

    func widens(_ folder: String) -> Bool {
        func isOrHolds(_ path: String) -> Bool { Paths.isInside(path, root: folder) }
        return folder == "/" || Self.isHomeOrVolume(folder)
            || HostGitConfinement.readDeniedPrefixes.contains(where: isOrHolds)
            || isOrHolds(dataRoot)
            || policy.contains { root in Paths.parent(root).map(isOrHolds) == true }
    }

    /// `/Users/<x>` or `/Volumes/<x>` (folded): a home or a volume. (A folder ABOVE one holds `/Users` or `/Volumes`,
    /// read-denied prefixes, which the callers test separately.)
    static func isHomeOrVolume(_ folder: String) -> Bool {
        let components = HostGitConfinementPaths.folded(folder).split(separator: HostGitConfinementPaths.slash)
        guard components.count == 2 else { return false }
        return components[0].elementsEqual("users".utf8) || components[0].elementsEqual("volumes".utf8)
    }
}

extension HostGitConfinement {
    /// The folders of the program this module runs in (the bundle and the executable's folder, as given and resolved):
    /// no location folder outside the roots may be or hold one (R1-H2; the helper lives beside the executable).
    static func ownProgramFolders() -> [String] {
        var folders: [String] = []
        let executableFolder: String? = Bundle.main.executablePath.flatMap { HostGitConfinementPaths.parent($0) }
        for candidate in [Bundle.main.bundlePath, executableFolder] {
            guard let candidate, HostGitConfinementPaths.isValidValue(candidate) else { continue }
            folders.append(candidate)
            if let resolved = HostGitConfinementFileFacts.live.realpath(candidate) { folders.append(resolved) }
        }
        return folders
    }
}

/// The module's log lines: a fixed vocabulary of keys and counts, never a path, a parameter or an argument. On Darwin
/// they go to the unified log under the host's bundle identifier, category `hostgit`; tests capture them with
/// `$testSink`.
enum HostGitConfinementLog {
    @TaskLocal static var testSink: (@Sendable (String) -> Void)?

    #if canImport(os)
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "hydrangea", category: "hostgit")
    #endif

    static func record(_ line: String) {
        if let sink = testSink {
            sink(line)
            return
        }
        #if canImport(os)
        logger.notice("\(line, privacy: .public)")
        #endif
    }
}

#if os(macOS)
/// The helper's code signature, checked against this process's team identifier (once per path and launch).
enum HostGitConfinementSignature {
    private static let verdicts = Mutex<[String: Bool]>([:])

    static func matchesOwnTeam(_ path: String) -> Bool {
        if let known = verdicts.withLock({ $0[path] }) { return known }
        let verdict = check(path)
        verdicts.withLock { $0[path] = verdict }
        return verdict
    }

    /// This process's team identifier, or nil when it has none (ad-hoc and development builds: nothing to compare).
    static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
            == errSecSuccess,
            let dictionary = information as? [String: Any]
        else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private static func check(_ path: String) -> Bool {
        guard let team = ownTeamIdentifier() else { return true }
        // A team identifier is ten upper-case letters and digits; anything else is not spliced into a requirement.
        guard !team.isEmpty, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else {
            return false
        }
        var helperCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &helperCode) == errSecSuccess,
              let helperCode
        else { return false }
        var requirement: SecRequirement?
        let text = "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement
        else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(helperCode, flags, requirement) == errSecSuccess
    }
}
#endif
