import Foundation
import HydrangeaProtocol

// Kernel gate G3 (docs/HYDRANGEAOS_KERNEL_GATE.md): the host-side, platform-neutral half of the
// hydrangeaos_gate wiring. Everything here is pure value logic — the projection of the host's lock
// table into one container VM's gate policy, and the decoding of the guest's raw events into the
// app-facing `HydrangeaGateEvent` — so it compiles (and is tested) without the Darwin-only
// Containerization framework. The coordinator (`HydrangeaGateCoordinator.swift`) owns the state
// and the Darwin adapter (`HydrangeaGateContainerTransport.swift`) speaks the vendored RPCs.

// MARK: - Mode switch

/// The guest kernel gate's mode, mirroring the vendored `GateMode` and the kernel's
/// `/sys/kernel/security/hydrangeaos_gate/mode`.
public enum HydrangeaGateMode: String, Sendable, Codable, CaseIterable {
    /// Every hook is a no-op; nothing is pushed beyond the mode itself and nothing is streamed.
    case off
    /// Report activity; a lock rule that would deny is reported as `wouldDeny` but allowed.
    case observe
    /// Report activity and deny (EPERM) a write to a path another session holds.
    case enforce
}

extension ContainerServiceSettings {
    /// Developer/experimental switch for the guest kernel gate (`off` / `observe` / `enforce`).
    /// Defaults to **observe** until the enforcement dogfood week (docs/HYDRANGEAOS_KERNEL_GATE.md
    /// G3 status): `defaults write <bundle-id> nucleic.container.kernelGateMode enforce` turns
    /// EPERM on, `off` is the kill switch. Read at every policy push, so a change reaches running
    /// containers on their next lock change or session exec.
    public static let kernelGateModeKey = "nucleic.container.kernelGateMode"

    public static var kernelGateMode: HydrangeaGateMode {
        defaults.string(forKey: kernelGateModeKey).flatMap(HydrangeaGateMode.init(rawValue:))
            ?? .observe
    }
}

// MARK: - Projection inputs

/// One held row of the host's lock table, as the gate sees it. Fenced releases (`releasing —
/// syncing files`, HYDRANGEA_SHARDING §17.4) are deliberately not projected: a fence resolves with
/// no lock event, so a kernel rule for it could outlive it as a stale EPERM. The PreToolUse lock
/// gate still blocks acquires on them.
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
    /// The session whose lock identity this session writes under — itself, or its Orchestra
    /// supervisor (`AppStore.orchestraLockOwner`): a worker edits the supervisor's checkout under
    /// the supervisor's locks, so the two must share one kernel subject or the supervisor's own
    /// enforce rules would deny its workers.
    public let lockIdentity: SessionID
    /// Absolute worktree path (identical inside the guest: the virtiofs share is mounted at the
    /// host path).
    public let worktree: String?
    /// The repo's common git dir when it lies outside the worktree (a linked worktree's `.git`).
    public let gitDir: String?
    /// `LockDomain.ref`, or nil when the session's project takes no locks (non-control projects).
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
    /// A `linux_container` scratch box owned by one session: root and otherwise unrestricted, but
    /// the whole container is that session's subject, so its shared worktree and git mounts are
    /// observed and lock-checked like the session's own sandbox.
    case scratch(owner: SessionID)
}

/// A container VM as the coordinator tracks it.
public struct HydrangeaGateContainerDescriptor: Sendable, Hashable {
    /// The guest container id (the engine's — possibly randomized physical — name).
    public let containerID: String
    /// The stable logical name the app keys containers by; carried on every event.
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

    /// Classify a logical container name: a `linux_container` scratch box is named
    /// `<scratchPrefix><owner short id>-<label>`. Returns that short id, or nil for a session
    /// sandbox.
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
    public let mode: HydrangeaGateMode
    public let roots: [String]
    public let rules: [HydrangeaGateRule]
    public let bindings: [HydrangeaGateBinding]
    /// Roots the plan wanted but the kernel's cap left out (C3 A3). Not pushed: the trace reads it
    /// as "writes under these were never reported", so it cannot claim a clean file-write window.
    public let droppedRoots: [String]

    public init(
        mode: HydrangeaGateMode, roots: [String] = [], rules: [HydrangeaGateRule] = [],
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
/// session — and every Orchestra worker writing under its supervisor's locks — is the same subject,
/// which is what lets the holder's own writes pass its enforce rule.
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
    static let maxRoots = 64
    static let maxRules = 4096
    static let maxPathBytes = 4095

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
        mode: HydrangeaGateMode,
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
    static func join(_ worktree: String, _ relative: String) -> String? {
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
    static func normalizedAbsolute(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        var parts: [Substring] = []
        for c in path.split(separator: "/", omittingEmptySubsequences: true) where c != "." {
            if c == ".." { _ = parts.popLast() } else { parts.append(c) }
        }
        let out = "/" + parts.joined(separator: "/")
        return out.utf8.count <= maxPathBytes ? out : nil
    }

    /// Componentwise prefix test (the kernel's `hg_paths_overlap`, root-covers-path direction).
    static func covers(_ root: String, _ path: String) -> Bool {
        guard let r = normalizedAbsolute(root) else { return false }
        return path == r || path.hasPrefix(r == "/" ? "/" : r + "/")
    }
}

// MARK: - Events

/// One guest gate event before attribution — a platform-neutral mirror of the vendored
/// `GateEvent`, so decoding is testable without Containerization.
public struct HydrangeaGateRawEvent: Sendable, Hashable {
    public enum Kind: Sendable, Hashable { case exec, write, read, connect, mount, unknown(Int) }
    public enum Action: Sendable, Hashable { case observed, wouldDeny, denied, reported, unknown(Int) }

    public var seq: UInt64
    public var subjectID: UInt64
    public var cgroupID: UInt64
    /// Total kernel ring drops so far; a jump between events means events were lost in the guest.
    public var dropped: UInt64
    public var pid: UInt32
    public var kind: Kind
    public var action: Action
    public var aux: UInt32
    public var comm: String
    public var path: String

    public init(
        seq: UInt64, subjectID: UInt64, cgroupID: UInt64 = 0, dropped: UInt64 = 0, pid: UInt32,
        kind: Kind, action: Action, aux: UInt32 = 0, comm: String, path: String
    ) {
        self.seq = seq
        self.subjectID = subjectID
        self.cgroupID = cgroupID
        self.dropped = dropped
        self.pid = pid
        self.kind = kind
        self.action = action
        self.aux = aux
        self.comm = comm
        self.path = path
    }
}

/// The app-facing kernel gate event: what a session did inside a container VM and what the gate
/// decided. Delivered to `AppStore.hydrangeaGateEventsDidArrive(_:)` in batches.
public struct HydrangeaGateEvent: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case exec
        case write
        /// A read of a path a report rule marks as a credential.
        case credentialRead
        case connect
        case mount
        case unknown
    }

    public enum Verdict: String, Sendable, Hashable, Codable {
        /// Allowed and reported (includes a reported credential read).
        case observed
        /// Observe mode: a lock rule would have denied this write; it was allowed.
        case wouldDeny
        /// Enforce mode: denied with EPERM.
        case denied
    }

    /// Write operation of a `.write` event (the kernel's `aux`).
    public enum WriteOperation: UInt32, Sendable, Hashable, Codable {
        case openForWrite = 1, truncate, create, unlink, rmdir, symlink, link, rename
    }

    /// The container's stable **logical** name (`nucleic-control-claude`, `nucleic-<short>`, a
    /// scratch box's name) — not the randomized physical one.
    public let containerID: String
    /// The session the acting task is attributed to — its lock identity, so an Orchestra worker
    /// reports as its supervisor. nil when the subject is unknown to this host.
    public let sessionID: SessionID?
    public let kind: Kind
    /// File or exec path, or for `.connect` the address (e.g. `tcp4 1.2.3.4:443`).
    public let target: String
    public let verdict: Verdict
    /// Host receive time (the kernel record carries no wall clock).
    public let timestamp: Date
    /// Guest-monotonic sequence number, unique within one container VM generation.
    public let seq: UInt64
    public let pid: UInt32
    /// The acting task's `comm` (≤ 15 bytes).
    public let command: String
    public let writeOperation: WriteOperation?
    /// `.connect` destination port.
    public let port: UInt32?
    /// The kernel subject the record named (per lock identity, not per session).
    public let subjectID: UInt64
    /// The acting task's cgroup, which is per exec; nil when the kernel did not name one. The trace
    /// (C3 §2.3) uses it to tell sessions that share a subject apart.
    public let cgroupID: UInt64?
    /// The container VM generation `seq` belongs to; empty when not known. A restart resets `seq`,
    /// so the trace keys its dedup on this too.
    public let generationID: String
    /// The kernel ring's cumulative drop counter as of this record: a jump between records means
    /// events were lost in the guest.
    public let guestDropped: UInt64

    public var id: String { "\(containerID)#\(seq)" }

    public init(
        containerID: String, sessionID: SessionID?, kind: Kind, target: String, verdict: Verdict,
        timestamp: Date, seq: UInt64, pid: UInt32, command: String,
        writeOperation: WriteOperation? = nil, port: UInt32? = nil,
        subjectID: UInt64 = 0, cgroupID: UInt64? = nil, generationID: String = "",
        guestDropped: UInt64 = 0
    ) {
        self.subjectID = subjectID
        self.cgroupID = cgroupID
        self.generationID = generationID
        self.guestDropped = guestDropped
        self.containerID = containerID
        self.sessionID = sessionID
        self.kind = kind
        self.target = target
        self.verdict = verdict
        self.timestamp = timestamp
        self.seq = seq
        self.pid = pid
        self.command = command
        self.writeOperation = writeOperation
        self.port = port
    }

    /// Attribute and type one raw guest event.
    public init(
        raw: HydrangeaGateRawEvent, containerID: String, session: SessionID?, at timestamp: Date,
        generationID: String = ""
    ) {
        let kind: Kind
        switch raw.kind {
        case .exec: kind = .exec
        case .write: kind = .write
        case .read: kind = .credentialRead
        case .connect: kind = .connect
        case .mount: kind = .mount
        case .unknown: kind = .unknown
        }
        let verdict: Verdict
        switch raw.action {
        case .wouldDeny: verdict = .wouldDeny
        case .denied: verdict = .denied
        case .observed, .reported, .unknown: verdict = .observed
        }
        self.init(
            containerID: containerID, sessionID: session, kind: kind, target: raw.path,
            verdict: verdict, timestamp: timestamp, seq: raw.seq, pid: raw.pid, command: raw.comm,
            writeOperation: kind == .write ? WriteOperation(rawValue: raw.aux) : nil,
            port: kind == .connect ? raw.aux : nil,
            subjectID: raw.subjectID, cgroupID: raw.cgroupID == 0 ? nil : raw.cgroupID,
            generationID: generationID, guestDropped: raw.dropped)
    }
}

/// Bounded hand-off of event batches from the per-container streams to the app. A consumer that
/// is absent or slower than the guests never grows memory: the buffer keeps the newest `capacity`
/// batches, and every batch it sheds is counted in `droppedBatches` / `droppedEvents`.
public final class HydrangeaGateEventSink: @unchecked Sendable {
    public let stream: AsyncStream<[HydrangeaGateEvent]>
    private let continuation: AsyncStream<[HydrangeaGateEvent]>.Continuation
    private let lock = NSLock()
    private var droppedBatchCount: UInt64 = 0
    private var droppedEventCount: UInt64 = 0

    public init(capacity: Int = 64) {
        (stream, continuation) = AsyncStream<[HydrangeaGateEvent]>.makeStream(
            bufferingPolicy: .bufferingNewest(capacity))
    }

    public func yield(_ batch: [HydrangeaGateEvent]) {
        guard !batch.isEmpty else { return }
        switch continuation.yield(batch) {
        case .dropped(let shed):
            lock.withLock {
                droppedBatchCount += 1
                droppedEventCount += UInt64(shed.count)
            }
        case .terminated:
            lock.withLock {
                droppedBatchCount += 1
                droppedEventCount += UInt64(batch.count)
            }
        case .enqueued:
            break
        @unknown default:
            break
        }
    }

    public var droppedBatches: UInt64 { lock.withLock { droppedBatchCount } }
    public var droppedEvents: UInt64 { lock.withLock { droppedEventCount } }
}
