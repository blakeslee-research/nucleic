import Foundation
import HydrangeaProtocol

// The hydrangeaOS kernel gate's host-side core (C1 plan §5.3, slice W3): the projection of a host's
// lock table into one container VM's gate policy. Pure value logic, so it compiles and is tested on
// every platform without the Containerization framework. The coordinator
// (`HydrangeaGateCoordinator.swift`) owns the state; a platform adapter speaks the guest's RPCs
// through `HydrangeaGateTransport`; the embedding host supplies its product state through
// `HydrangeaGateDelegate`. The guest kernel's ABI is hydrangea/os/kernel/hydrangeaos_gate/README.md.

// MARK: - Projection inputs

/// One held row of the host's lock table, as the gate sees it. Fenced releases (`releasing —
/// syncing files`, HYDRANGEA_SHARDING §17.4) are deliberately not projected: a fence resolves with
/// no lock event, so a kernel rule for it could outlive it as a stale EPERM. The host's tool-level
/// lock gate still blocks acquires on them.
public struct HydrangeaGateLockHold: Sendable, Hashable {
    public let holder: SessionID
    /// `LockDomain.ref` — the root tree every contending session shares.
    public let domain: String
    /// Repo-relative path (a file or a directory prefix).
    public let path: String

    public init(holder: SessionID, domain: String, path: String) {
        self.holder = holder
        self.domain = domain
        self.path = path
    }
}

/// What the gate needs to know about one session living in a container VM.
public struct HydrangeaGateSessionInfo: Sendable, Hashable {
    public let sessionID: SessionID
    /// The session whose lock identity this session writes under — itself, or the supervisor of
    /// the multi-agent run it works for (the host's `lockIdentity(of:)`): a worker edits the
    /// supervisor's checkout under the supervisor's locks, so the two must share one kernel subject
    /// or the supervisor's own enforce rules would deny its workers.
    public let lockIdentity: SessionID
    /// Absolute worktree path (identical inside the guest: the virtiofs share is mounted at the
    /// host path).
    public let worktree: String?
    /// The repo's common git dir when it lies outside the worktree (a linked worktree's `.git`).
    public let gitDir: String?
    /// `LockDomain.ref`, or nil when the session's project takes no locks.
    public let domain: String?

    public init(
        sessionID: SessionID, lockIdentity: SessionID, worktree: String?, gitDir: String?,
        domain: String?
    ) {
        self.sessionID = sessionID
        self.lockIdentity = lockIdentity
        self.worktree = worktree
        self.gitDir = gitDir
        self.domain = domain
    }
}

/// Which kind of container VM a policy is for.
public enum HydrangeaGateContainerKind: Sendable, Hashable {
    /// A session sandbox (shared control container or per-session container): each session exec
    /// is bound by exec id to its session's subject before its process starts.
    case session
    /// A scratch box owned by one session: root and otherwise unrestricted, but the whole container
    /// is that session's subject, so its shared worktree and git mounts are observed and
    /// lock-checked like the session's own sandbox.
    case scratch(owner: SessionID)
}

/// A container VM as the coordinator tracks it.
public struct HydrangeaGateContainerDescriptor: Sendable, Hashable {
    /// The guest container id (the engine's — possibly randomized physical — name).
    public let containerID: String
    /// The stable logical name the host keys containers by; carried on every event.
    public let logicalName: String
    public let kind: HydrangeaGateContainerKind
    /// Writable mount destinations (absolute guest paths) — a scratch box's watched roots.
    public let writableMounts: [String]

    public init(
        containerID: String, logicalName: String, kind: HydrangeaGateContainerKind,
        writableMounts: [String]
    ) {
        self.containerID = containerID
        self.logicalName = logicalName
        self.kind = kind
        self.writableMounts = writableMounts
    }

    /// Classify a logical container name: a scratch box is named `<scratchPrefix><owner short
    /// id>-<label>` (``WorkspaceNaming/scratchNamePrefix``). Returns that short id, or nil for a
    /// session sandbox.
    public static func scratchOwnerShort(logicalName: String, scratchPrefix: String) -> String? {
        guard logicalName.hasPrefix(scratchPrefix) else { return nil }
        let short = logicalName.dropFirst(scratchPrefix.count).prefix { $0 != "-" }
        return short.isEmpty ? nil : String(short)
    }
}

// MARK: - Projection output (mirrors the vendored GatePolicy; Equatable so unchanged pushes skip)

public struct HydrangeaGateRule: Sendable, Hashable, Comparable {
    public let subjectID: UInt64
    public let read: Bool
    public let write: Bool
    public let enforce: Bool
    public let path: String

    public init(subjectID: UInt64, read: Bool, write: Bool, enforce: Bool, path: String) {
        self.subjectID = subjectID
        self.read = read
        self.write = write
        self.enforce = enforce
        self.path = path
    }

    /// A file lock held by `holder` (the vendored `GateRule.lock`): another subject's write under
    /// `path` is EPERM in enforce mode and reported as would-deny in observe mode.
    public static func lock(path: String, holder: UInt64) -> HydrangeaGateRule {
        .init(subjectID: holder, read: false, write: true, enforce: true, path: path)
    }

    /// A credential report rule (C3 A3): any subject's read under `path` is reported, never denied.
    /// `enforce` is false in every mode, `enforce` included — a report rule must not turn the
    /// gate's kernel mode into a way to break a tool that legitimately reads its own token.
    public static func report(path: String) -> HydrangeaGateRule {
        .init(subjectID: 0, read: true, write: false, enforce: false, path: path)
    }

    public static func < (a: Self, b: Self) -> Bool {
        (a.path, a.subjectID) < (b.path, b.subjectID)
    }
}

public struct HydrangeaGateBinding: Sendable, Hashable {
    public let containerID: String
    /// nil binds the whole container (a scratch box).
    public let execID: String?
    public let subjectID: UInt64

    public init(containerID: String, execID: String?, subjectID: UInt64) {
        self.containerID = containerID
        self.execID = execID
        self.subjectID = subjectID
    }
}

public struct HydrangeaGatePlan: Sendable, Hashable {
    public let mode: WorkspaceGateMode
    public let roots: [String]
    public let rules: [HydrangeaGateRule]
    public let bindings: [HydrangeaGateBinding]
    /// Roots the plan wanted but the kernel's cap left out (C3 A3). Not pushed: the trace reads it
    /// as "writes under these were never reported", so it cannot claim a clean file-write window.
    public let droppedRoots: [String]

    public init(
        mode: WorkspaceGateMode, roots: [String] = [], rules: [HydrangeaGateRule] = [],
        bindings: [HydrangeaGateBinding] = [], droppedRoots: [String] = []
    ) {
        self.mode = mode
        self.roots = roots
        self.rules = rules
        self.bindings = bindings
        self.droppedRoots = droppedRoots
    }
}

// MARK: - Subjects

/// Host-chosen kernel subject ids. One per **lock identity** (not per exec): every exec of a
/// session — and every worker writing under its supervisor's locks — is the same subject, which is
/// what lets the holder's own writes pass its enforce rule.
public enum HydrangeaGateSubject {
    /// Stable, nonzero id for a session (FNV-1a 64 of its raw id). 0 means "any" in a report rule,
    /// so it is remapped.
    public static func id(for session: SessionID) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in session.rawValue.utf8 {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01b3
        }
        return h == 0 ? 1 : h
    }
}

// MARK: - The projection

public enum HydrangeaGateProjection {
    /// Kernel table caps (hydrangea/os/kernel/hydrangeaos_gate: HG_MAX_ROOTS / HG_MAX_RULES / path < 4096).
    public static let maxRoots = 64
    public static let maxRules = 4096
    public static let maxPathBytes = 4095

    /// Project the host's lock table into one container VM's gate policy.
    ///
    /// - Rules: for every member session `S` with a lock domain and a worktree, and every lock row
    ///   `(H, D, p)` with `D == S.domain`, emit `lock(path: S.worktree/p, holder: subject(H))`.
    ///   When `H` is `S`'s own lock identity that binds the path to `S` (it writes freely; every
    ///   other subject is checked). When `H` is another session it is the non-holder rule: `S`'s
    ///   write to its own copy of `p` is EPERM in enforce mode and `wouldDeny` in observe mode.
    /// - Bindings: a session container binds each registered exec to its session's lock identity;
    ///   a scratch box binds the whole container to its owner.
    /// - Roots (the volume bound on ordinary-write reports): the members' worktrees and git dirs
    ///   for a session container; the writable mounts (shared worktree + git dir) for a scratch box.
    /// - `off` projects to an empty table: the kernel is a no-op and nothing is attributed.
    /// - `sharedRoots` (C3 A3, session containers): writable shared mounts to report ordinary
    ///   writes under, beyond the members' worktrees and git dirs. A mount a kept root already
    ///   covers adds nothing. The members' own roots are never displaced; when the rest would pass
    ///   the kernel's cap the broadest mounts go first and are named in `droppedRoots`.
    /// - `credentialPaths` (C3 A3): paths whose reads the kernel reports, as report-only rules
    ///   (`enforce: false` in every mode). A scratch box keeps only those under its mounts.
    public static func plan(
        container: HydrangeaGateContainerDescriptor,
        execBindings: [(execID: String, session: SessionID)],
        members: [SessionID: HydrangeaGateSessionInfo],
        holds: [HydrangeaGateLockHold],
        mode: WorkspaceGateMode,
        sharedRoots: [String] = [],
        credentialPaths: [String] = []
    ) -> HydrangeaGatePlan {
        guard mode != .off else { return HydrangeaGatePlan(mode: .off) }

        func identity(_ sid: SessionID) -> SessionID { members[sid]?.lockIdentity ?? sid }

        var bindings: [HydrangeaGateBinding] = []
        var memberIDs: [SessionID] = []
        var roots: [String] = []
        switch container.kind {
        case .session:
            var seen = Set<String>()
            for (execID, sid) in execBindings where seen.insert(execID).inserted {
                bindings.append(.init(
                    containerID: container.containerID, execID: execID,
                    subjectID: HydrangeaGateSubject.id(for: identity(sid))))
                if !memberIDs.contains(sid) { memberIDs.append(sid) }
            }
            for sid in memberIDs {
                if let wt = members[sid]?.worktree { roots.append(wt) }
                if let git = members[sid]?.gitDir { roots.append(git) }
            }
        case .scratch(let owner):
            bindings.append(.init(
                containerID: container.containerID, execID: nil,
                subjectID: HydrangeaGateSubject.id(for: identity(owner))))
            memberIDs = [owner]
            roots = container.writableMounts
        }

        var rules = Set<HydrangeaGateRule>()
        for sid in memberIDs {
            guard let info = members[sid], let domain = info.domain, let wt = info.worktree else {
                continue
            }
            for hold in holds where hold.domain == domain {
                guard let path = join(wt, hold.path) else { continue }
                // A scratch box only sees what it mounts; a rule outside its mounts is dead weight.
                if case .scratch = container.kind,
                    !container.writableMounts.contains(where: { covers($0, path) })
                {
                    continue
                }
                rules.insert(.lock(path: path, holder: HydrangeaGateSubject.id(for: hold.holder)))
            }
        }

        var cleanRoots = Set(roots.compactMap(normalizedAbsolute)).sorted()
        var droppedRoots: [String] = []
        if cleanRoots.count > maxRoots {
            droppedRoots = Array(cleanRoots.dropFirst(maxRoots))
            cleanRoots = Array(cleanRoots.prefix(maxRoots))
        }
        if case .session = container.kind {
            // Most specific first (deepest, then by path), so the cap drops the broadest mounts.
            let extras = Set(sharedRoots.compactMap(normalizedAbsolute)).sorted {
                let (l, r) = (depth($0), depth($1))
                return l != r ? l > r : $0 < $1
            }
            var kept = cleanRoots
            for extra in extras where !kept.contains(where: { covers($0, extra) }) {
                if kept.count < maxRoots { kept.append(extra) } else { droppedRoots.append(extra) }
            }
            cleanRoots = kept.sorted()
            droppedRoots.sort()
        }

        let reportRules: [HydrangeaGateRule] = Set(credentialPaths.compactMap(normalizedAbsolute))
            .filter { path in
                if case .scratch = container.kind {
                    return container.writableMounts.contains { covers($0, path) }
                }
                return true
            }
            .sorted().map { .report(path: $0) }
        let lockRules = rules.sorted().prefix(max(0, maxRules - reportRules.count))
        return HydrangeaGatePlan(
            mode: mode,
            roots: cleanRoots,
            rules: Array(lockRules) + reportRules,
            bindings: bindings,
            droppedRoots: droppedRoots)
    }

    private static func depth(_ path: String) -> Int {
        path.split(separator: "/", omittingEmptySubsequences: true).count
    }

    /// `worktree/relative`, or nil when `relative` is empty, absolute, escapes with `..`, or the
    /// result exceeds the kernel's path cap — never a row the kernel would reject (one bad row
    /// fails the whole table write).
    public static func join(_ worktree: String, _ relative: String) -> String? {
        guard let base = normalizedAbsolute(worktree) else { return nil }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true)
            .filter { $0 != "." }
        guard !relative.hasPrefix("/"), !parts.isEmpty, !parts.contains("..") else { return nil }
        let path = (base == "/" ? "" : base) + "/" + parts.joined(separator: "/")
        return path.utf8.count <= maxPathBytes ? path : nil
    }

    /// Absolute, `.`/`..`-collapsed, no trailing slash; nil for a relative or oversized path.
    /// Purely lexical — `standardizingPath` would drop a `/private` prefix whenever the shorter path
    /// exists on the host, and the guest's `d_path` reports the identical (unshortened) mount path.
    public static func normalizedAbsolute(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for c in path.split(separator: "/", omittingEmptySubsequences: true) where c != "." {
            if c == ".." { _ = parts.popLast() } else { parts.append(c) }
        }
        let out = "/" + parts.joined(separator: "/")
        return out.utf8.count <= maxPathBytes ? out : nil
    }

    /// Componentwise prefix test (the kernel's `hg_paths_overlap`, root-covers-path direction).
    public static func covers(_ root: String, _ path: String) -> Bool {
        guard let r = normalizedAbsolute(root) else { return false }
        return path == r || path.hasPrefix(r == "/" ? "/" : r + "/")
    }
}
