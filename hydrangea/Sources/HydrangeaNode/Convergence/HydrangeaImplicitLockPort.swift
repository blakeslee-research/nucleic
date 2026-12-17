import Foundation
import HydrangeaConvergence
import HydrangeaCore
import HydrangeaProtocol

/// The holder naming of the device user's implicit locks, in one place: how a holder name is BUILT
/// and how it is PARSED. The authority's update-on-grant skips exactly these (and wire-arbitrated
/// sessions that no controller runs here): a holder that is no chat has no worktree to bring up to
/// its parent.
///
/// THREE kinds of holder id must be told apart for ever, by `parse`:
/// 1. a chat's session id: `SessionID.generate()` (a UUID string, no `@`) or a backend's own id
///    (UUID-shaped). It never starts with `user@`.
/// 2. the PER-PATH shape `user@<device>:<path>`, one holder per path. Written by every build up to
///    and including part A of OPT-1.5; a host that does not announce `canTryAcquireLocks` is still
///    spoken to in it, and records and ledgers already written keep it. The first `:` after the
///    prefix ends the device; the path after it may contain anything (`#`, `:`, `@`).
/// 3. the PER-PROJECT shape `user@<device>#<project uuid, lower case>`: ONE holder for every path of
///    a request and of the whole project, so a request of N paths is one engine call and one ledger
///    record. The project is part of the name because the authority keeps ONE origin record
///    (device and project) per holder: a holder shared across projects would have its release
///    refused as `wrong-project` after an acquire in another project, and its ledger records
///    attributed to the last project asked. A device id never contains `:`, so an id with no `:`
///    after the prefix is this shape; the project suffix is the last 37 characters.
///
/// The cost of a holder being taken for the wrong kind is bounded: a chat taken for implicit would
/// only lose its update-on-grant (the lock is still granted and held).
enum HydrangeaImplicitLockHolder {
    static let prefix = "user@"

    enum Shape: Equatable {
        case perPath(device: String)
        /// `project` is nil for a bare `user@<device>` (the shape section 5.2 of the design named
        /// before the project was put into the name; no build writes it, a reader still accepts it).
        case shared(device: String, project: UUID?)

        var device: String {
            switch self {
            case .perPath(let device), .shared(let device, _): return device
            }
        }
    }

    /// The per-path holder: `user@<device>:<path>`.
    static func name(device: String, path: String) -> String { "\(prefix)\(device):\(path)" }

    /// The per-project holder: `user@<device>#<project uuid, lower case>`.
    static func shared(device: String, project: UUID) -> String {
        "\(prefix)\(device)#\(project.uuidString.lowercased())"
    }

    /// Which shape `id` is, or nil when it is a chat session id (or anything that is not an
    /// implicit holder).
    static func parse(_ id: String) -> Shape? {
        guard id.hasPrefix(prefix) else { return nil }
        let rest = id.dropFirst(prefix.count)
        if let colon = rest.firstIndex(of: ":") {
            let device = rest[..<colon]
            return device.isEmpty ? nil : .perPath(device: String(device))
        }
        guard !rest.isEmpty else { return nil }
        // `#` + a canonical (lower-case, 36 character) UUID at the very end.
        let suffixLength = 1 + 36
        if rest.count > suffixLength {
            let hash = rest.index(rest.endIndex, offsetBy: -suffixLength)
            let candidate = String(rest[rest.index(after: hash)...])
            if rest[hash] == "#", let uuid = UUID(uuidString: candidate),
                uuid.uuidString.lowercased() == candidate
            {
                return .shared(device: String(rest[..<hash]), project: uuid)
            }
        }
        return .shared(device: String(rest), project: nil)
    }

    /// Whether `id` is an implicit holder of either shape.
    static func matches(_ sessionID: String) -> Bool { parse(sessionID) != nil }

    /// The device an implicit holder names, for either shape; nil for anything else.
    static func device(of holder: String) -> String? { parse(holder)?.device }

    /// The engine's own path normalisation (`ConflictDetector.normalize`, internal to the core
    /// module): trim, strip a leading `./` and `/`, strip trailing `/`.
    static func normalizedPath(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespaces)
        while p.hasPrefix("./") { p.removeFirst(2) }
        while p.hasPrefix("/") { p.removeFirst() }
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

/// What `HydrangeaService.remoteLockAuthority` reports for a lock-chain head that exists but whose
/// manifest cannot be read yet: not "nobody" (review F11). `HydrangeaLockAuthority` reads it as
/// "another host may be the authority" while another roster member exists.
enum HydrangeaLockChainHead {
    /// Never a real device id (those are 64 hex characters). It can reach the app only while the
    /// roster is unknown, as the "authority" a lock wait names: readable, and unreachable.
    static let unreadable = "unreadable-lock-head"
}

/// The parked-path fold check (A4) as a pure function, so a test can feed it a real
/// `HydrangeaLockFold`: which of `paths` the fold's `held` table shows held by a holder other than
/// this device's own implicit holder (either shape: per path, or per project), directory-aware (a
/// held `src` holds `src/a.swift`: review F7). A path the fold does not hold (or holds only as
/// itself) is not in the answer: it is asked. A holder that is not an implicit holder, or is one of
/// another device, is "elsewhere": a build that does not know a holder shape reads it as someone
/// else's, never as free and never as its own.
enum HydrangeaImplicitFoldCheck {
    static func heldElsewhere(
        held: [String: HydrangeaLockFold.Holder], paths: Set<String>, device: String
    ) -> Set<String> {
        var elsewhere = Set<String>()
        guard !held.isEmpty else { return elsewhere }
        for path in paths {
            let normalized = HydrangeaImplicitLockHolder.normalizedPath(path)
            guard !normalized.isEmpty else { continue }
            var candidate = normalized
            while true {
                if let holder = held[candidate],
                    HydrangeaImplicitLockHolder.device(of: holder.sessionID) != device
                {
                    elsewhere.insert(path)
                    break
                }
                guard let slash = candidate.lastIndex(of: "/") else { break }
                candidate = String(candidate[..<slash])
            }
        }
        return elsewhere
    }
}

extension HydrangeaImplicitFoldCheck {
    /// The paths the fold's `held` table shows held by THIS device's own implicit holder for `project`
    /// (review R2-F3b and the reconciliation of the periodic settle): the per-project holder
    /// `user@<device>#<project>`, answered `true`, and the per-path holder `user@<device>:<path>`,
    /// answered `false`, keyed by the path. A per-path holder whose name is not exactly the one this
    /// port would build for that path is not claimed (the port could not release it by name), and a
    /// holder of another device or another project, a chat, or the bare `user@<device>` is never
    /// this device's to release here.
    static func heldBy(
        held: [String: HydrangeaLockFold.Holder], device: String, project: UUID
    ) -> [String: Bool] {
        var mine: [String: Bool] = [:]
        for (path, holder) in held {
            switch HydrangeaImplicitLockHolder.parse(holder.sessionID) {
            case .shared(let owner, let holderProject)?:
                if owner == device, holderProject == project { mine[path] = true }
            case .perPath(let owner)?:
                if owner == device,
                    holder.sessionID == HydrangeaImplicitLockHolder.name(device: device, path: path)
                {
                    mine[path] = false
                }
            case nil:
                break
            }
        }
        return mine
    }
}

/// When each path was last DENIED by the authority over the wire, for the retry backstop, and which
/// paths are being asked right now. A class: the port is a value, copied into closures.
final class HydrangeaImplicitAskLog: @unchecked Sendable {
    private let lock = NSLock()
    private var denied: [String: Date] = [:]
    private var inFlight = Set<String>()

    /// When `path` was last answered "denied", if it was and the entry has not been pruned.
    func lastDenied(_ path: String) -> Date? { lock.withLock { denied[path] } }

    /// Notes answered denials at `date` and drops entries older than `expiring` (they can no
    /// longer suppress anything), so the table stays as small as the parked set.
    func recordDenied(_ paths: [String], at date: Date, expiring: TimeInterval) {
        lock.withLock {
            for path in paths { denied[path] = date }
            if denied.count > 64 {
                denied = denied.filter { date.timeIntervalSince($0.value) < expiring }
            }
        }
    }
    func forget(_ paths: [String]) {
        lock.withLock { for path in paths { denied[path] = nil } }
    }
    var count: Int { lock.withLock { denied.count } }

    /// Marks `paths` as being asked now and returns those that were NOT already being asked: a
    /// second concurrent ask of one path (the retry and a fresh write can overlap) is not sent.
    func begin(_ paths: [String]) -> [String] {
        lock.withLock { paths.filter { inFlight.insert($0).inserted } }
    }
    func end(_ path: String) { lock.withLock { _ = inFlight.remove(path) } }
    func isInFlight(_ path: String) -> Bool { lock.withLock { inFlight.contains(path) } }
    var inFlightPaths: Set<String> { lock.withLock { inFlight } }
}

/// A one-shot gate any number of tasks may wait on: `wait` returns once `finish` has been called, or
/// the waiting task is cancelled (the caller checks `Task.isCancelled` after it).
final class HydrangeaImplicitReleaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func finish() {
        lock.lock()
        finished = true
        let pending = waiters
        waiters = [:]
        lock.unlock()
        for continuation in pending.values { continuation.resume() }
    }

    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if finished || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let continuation = waiters.removeValue(forKey: id)
            lock.unlock()
            continuation?.resume()
        }
    }
}

/// Where and under which holder name each path was last GRANTED, so a release goes with the name the
/// grant was made under (the SHAPE, shared or per path, is what is remembered; WHERE it goes is
/// resolved at release time: the project's authority NOW, review F3). A class: the port is a value,
/// copied into closures.
///
/// An entry is `certain` once an answer said "granted". It is UNCERTAIN when the answer is not known
/// to have reached this device (a batched request whose decision was lost or timed out: the host may
/// have granted the paths), or when a release was not confirmed (the RELEASE-PENDING set). A later
/// ask of an uncertain path settles it (the host answers a path its holder already holds as granted:
/// the request is idempotent); an uncertain path nobody asks again is released by the next call on
/// the port (`settleStrays`), to the authority of that moment, again and again, spaced further and
/// further apart, until an authority confirms: a hold the client no longer knows is never forgotten.
final class HydrangeaImplicitGrantLog: @unchecked Sendable {
    struct Grant: Equatable, Sendable {
        /// The per-project holder (true) or the per-path holder (false).
        var shared: Bool
        /// The device the grant was made on; nil: this host's own engine. Informational once the
        /// authority has moved: a release goes to the current one.
        var authority: String?
        var certain: Bool
        var attempts = 0
        var lastAttempt: Date?
        /// When the authority last answered (or failed to answer) an ask of this path, or when
        /// `reconcile` adopted the entry: the age the fold's lag is judged against. Nil: unknown,
        /// which is never old enough to settle.
        var since: Date?
    }

    /// The first spacing of two release attempts of one uncertain path; it doubles per attempt up
    /// to `maxStrayDelay`.
    static let strayDelay: TimeInterval = 5
    static let maxStrayDelay: TimeInterval = 80

    /// One batch of uncertain paths a call took to release; `gate` ends when the attempt is over.
    struct StrayBatch {
        let items: [(path: String, grant: Grant)]
        let gate: HydrangeaImplicitReleaseGate
    }

    private let lock = NSLock()
    private var grants: [String: Grant] = [:]
    /// Paths some call of the port is deciding right now (an ask or a release): a stray release
    /// never starts on one.
    private var deciding: [String: Int] = [:]
    /// Paths a stray release is in flight for: an ask of one waits for it to end (review F2).
    private var releasing: [String: HydrangeaImplicitReleaseGate] = [:]

    func enter(_ paths: [String]) { lock.withLock { for path in paths { deciding[path, default: 0] += 1 } } }
    func leave(_ paths: [String]) {
        lock.withLock {
            for path in paths {
                guard let count = deciding[path] else { continue }
                deciding[path] = count > 1 ? count - 1 : nil
            }
        }
    }

    func note(
        _ paths: [String], shared: Bool, authority: String?, certain: Bool, at date: Date? = nil
    ) {
        lock.withLock {
            for path in paths {
                grants[path] = Grant(shared: shared, authority: authority, certain: certain, since: date)
            }
        }
    }
    func grant(for path: String) -> Grant? { lock.withLock { grants[path] } }
    func forget(_ paths: [String]) { lock.withLock { for path in paths { grants[path] = nil } } }
    func markUncertain(_ paths: [String]) {
        lock.withLock {
            for path in paths { grants[path]?.certain = false }
        }
    }
    /// A release that was not confirmed: the path is kept, uncertain, under the shape it was taken
    /// with, to be released again.
    func markReleasePending(_ paths: [String: Bool], at date: Date) {
        lock.withLock {
            for (path, shared) in paths {
                var grant = grants[path]
                    ?? Grant(shared: shared, authority: nil, certain: false, since: date)
                grant.shared = shared
                grant.certain = false
                grant.attempts = max(grant.attempts, 1)
                grant.lastAttempt = date
                grants[path] = grant
            }
        }
    }
    var count: Int { lock.withLock { grants.count } }
    var uncertainCount: Int { lock.withLock { grants.values.filter { !$0.certain }.count } }

    /// The gates of the stray releases in flight for any of `paths` (each once).
    func releaseGates(covering paths: [String]) -> [HydrangeaImplicitReleaseGate] {
        lock.withLock {
            var seen: [HydrangeaImplicitReleaseGate] = []
            for path in paths {
                if let gate = releasing[path], !seen.contains(where: { $0 === gate }) { seen.append(gate) }
            }
            return seen
        }
    }

    /// The uncertain entries that no call is deciding or releasing now (`busy`), and whose last
    /// attempt is far enough back, each with one more attempt counted and marked as being released
    /// (so an ask of it waits). Nil when there are none.
    func takeStrays(at date: Date, busy: (String) -> Bool) -> StrayBatch? {
        lock.withLock {
            var out: [(path: String, grant: Grant)] = []
            let gate = HydrangeaImplicitReleaseGate()
            for (path, grant) in grants
            where !grant.certain && !busy(path) && deciding[path] == nil && releasing[path] == nil {
                if let last = grant.lastAttempt, grant.attempts > 0 {
                    let delay = min(
                        Self.strayDelay * Double(1 << min(grant.attempts - 1, 6)), Self.maxStrayDelay)
                    if date.timeIntervalSince(last) >= 0 && date.timeIntervalSince(last) < delay { continue }
                }
                grants[path]?.attempts += 1
                grants[path]?.lastAttempt = date
                releasing[path] = gate
                out.append((path, grants[path]!))
            }
            return out.isEmpty ? nil : StrayBatch(items: out, gate: gate)
        }
    }

    /// The attempt of `batch` is over: a confirmed path is forgotten, but only while its entry is
    /// still the uncertain one that was released (a newer, certain grant of the path stays); an
    /// unconfirmed one stays, to be tried again. Then the waiting asks go on.
    func finishStrays(_ batch: StrayBatch, confirmed: Set<String>) {
        lock.withLock {
            for (path, _) in batch.items {
                releasing[path] = nil
                if confirmed.contains(path), grants[path]?.certain == false { grants[path] = nil }
            }
        }
        batch.gate.finish()
    }

    /// What one `reconcile` pass did: paths adopted as release-pending (the fold shows this device's
    /// holder holding them and nothing here knows of it) and entries dropped as settled (the fold
    /// shows the holder does not hold them).
    struct Reconciliation: Equatable {
        var adopted: [String] = []
        var settled: [String] = []
    }

    /// Paths the fold showed held by this device's holder and that nothing here knew of, with when
    /// each was first seen so: they are adopted only after `grace` of that, continuously.
    private var strayCandidates: [String: Date] = [:]

    /// The two halves of the periodic settle that read the replicated fold (`foldHeld`: the paths it
    /// shows held by this device's own implicit holder, either shape, keyed by path, true for the
    /// per-project holder). A fold read that failed is never passed here: nothing is concluded.
    ///
    /// ADOPT (the device never leaves a path held under its own holder that it does not itself
    /// believe it holds). A fold path is a stray only while NOTHING here accounts for it: no entry in
    /// the log (certain or not), no call deciding it, no stray release on its way, no ask in flight
    /// (`inFlight`). It must be a stray in every pass for `grace`; then it becomes an uncertain entry
    /// with no attempt yet, which the very next `takeStrays` releases and retries like any other. A
    /// path accounted for again, or gone from the fold, starts its clock over.
    ///
    /// SETTLE (R2-F3b: a release owed for a hold the authority never had is not retried for ever). An
    /// uncertain entry is dropped once the fold shows its holder NOT holding it, `grace` after the
    /// last answer about the path (the fold must have had the time to show a grant that was just
    /// made), while nothing is deciding, releasing or asking it. A fold that lags can drop an entry
    /// for a hold that stands; the adopt half finds it again, `grace` later.
    ///
    /// Both fail to the safe side: an unknown age, a clock that stepped back and a busy path do
    /// nothing, and the next pass looks again.
    func reconcile(
        foldHeld: [String: Bool], inFlight: Set<String>, at date: Date, grace: TimeInterval
    ) -> Reconciliation {
        lock.withLock {
            var result = Reconciliation()
            let normalize = HydrangeaImplicitLockHolder.normalizedPath
            var accounted = Set<String>()
            for path in grants.keys { accounted.insert(normalize(path)) }
            for path in deciding.keys { accounted.insert(normalize(path)) }
            for path in releasing.keys { accounted.insert(normalize(path)) }
            for path in inFlight { accounted.insert(normalize(path)) }

            var strays = Set<String>()
            for path in foldHeld.keys where !accounted.contains(normalize(path)) { strays.insert(path) }
            strayCandidates = strayCandidates.filter { strays.contains($0.key) }
            for path in strays.sorted() {
                guard let first = strayCandidates[path] else {
                    strayCandidates[path] = date
                    continue
                }
                guard date >= first, date.timeIntervalSince(first) >= grace else { continue }
                grants[path] = Grant(
                    shared: foldHeld[path] ?? true, authority: nil, certain: false, since: date)
                strayCandidates[path] = nil
                result.adopted.append(path)
            }

            let held = Set(foldHeld.keys.map(normalize))
            for (path, grant) in grants.sorted(by: { $0.key < $1.key })
            where !grant.certain && !held.contains(normalize(path)) && deciding[path] == nil
                && releasing[path] == nil && !inFlight.contains(path)
            {
                guard let since = grant.since, date >= since, date.timeIntervalSince(since) >= grace
                else { continue }
                grants[path] = nil
                result.settled.append(path)
            }
            return result
        }
    }
}

/// Phase 4's `ImplicitLockPort` over the lock vocabulary the sessions already use (B5 plan §3.3):
/// `HydrangeaLockManager.tryAcquire`/`release` when this host is the project's lock authority, the
/// lock wire when another host is.
///
/// OPT-1.5, wire part:
/// - ONE HOLDER AND ONE RECORD PER REQUEST. Locally, a request of N paths is one engine call under
///   the per-project holder (`user@<device>#<project>`): one `acquired` record, one wait for the
///   ledger chain, instead of N of each. Over the wire, a host that announced `canTryAcquireLocks`
///   in the Welcome of its CURRENT connection is asked by `hydrangeaLockTryAcquire` (chunks of
///   `HydrangeaLockTryLimits.maxPaths`, pipelined): per path decided in one engine turn, one record
///   for the granted set, nothing for a denied one, no waiter parked, nothing to take back. A host
///   that did not announce it is spoken to as before (one `hydrangeaLockAcquire` per path under the
///   per-path holder, part A's flow). The capability is read afresh on every call and a timeout or
///   a lost connection never concludes "old host": it is `unavailable` for that call only.
/// - Release goes with the name each grant was made under (`HydrangeaImplicitGrantLog` remembers the
///   shape) and to the project's authority AS IT IS WHEN THE RELEASE RUNS (review F3): after a
///   handover the successor holds the lock and only it can free it. One that cannot be delivered
///   stays in the log, uncertain, and is released again by later calls until an authority confirms.
///
/// From part A (no wire change):
/// - the per-path asks over the wire overlap, `window` at a time (the answer to each is still
///   per path; ordering of one path's ask and release is kept by `ImplicitPathLocks`, which never
///   asks a path whose release is in flight, and never asks one path twice at once here);
/// - the local authority decides each path in one atomic engine turn (`tryAcquire`); a local grant
///   is answered "granted" only after the engine's ledger record for it has been written and the
///   path is still held (a host superseded meanwhile revokes it before the answer, review F5), and
///   a revoked path is asked of the successor over the wire once;
/// - a parked path the replicated lock fold shows held by someone else is not asked over the wire
///   again until `retryBackstop` has passed since the last denied ask. A fold that lags can only
///   delay a grant by the backstop; it can never create one.
struct HydrangeaNodeImplicitLockPort: ImplicitLockPort {
    var deviceID: String
    var projectUUID: UUID
    var domain: LockDomain
    var engine: HydrangeaLockManager
    /// The device holding the project's lock authority, when it is not this one.
    var remoteAuthority: @Sendable () async -> String?
    var wireAcquire:
        @Sendable (_ holder: String, _ path: String, _ authority: String,
                   _ onQueued: @escaping @Sendable () -> Void) async
            -> HydrangeaLockDecisionMsg.Outcome?
    var wireRelease:
        @Sendable (_ holder: String, _ authority: String) async -> Bool
    /// The batched request: `paths` (at most `HydrangeaLockTryLimits.maxPaths`) under `holder`.
    /// Nil: no decision (never a grant). The default sends nothing.
    var wireTry:
        @Sendable (_ holder: String, _ paths: [String], _ authority: String) async
            -> HydrangeaLockTryDecision? = { _, _, _ in nil }
    /// Whether the authority's CURRENT connection announced `canTryAcquireLocks`: true, false, or
    /// nil when there is no live connection (nothing may be concluded, nothing is sent). The default
    /// is a host that did not announce it.
    var wireCapability: @Sendable (_ authority: String) async -> Bool? = { _ in false }
    /// Release `paths` of `holder` on the authority (`hydrangeaLockRelease` with a path list): one
    /// ledger record on the host. True only once the host confirmed.
    var wireReleasePaths:
        @Sendable (_ holder: String, _ paths: [String], _ authority: String) async -> Bool =
            { _, _, _ in false }
    /// Which of `paths` the project's replicated lock fold shows held by a holder other than this
    /// device's own implicit holder. A path the fold shows free, fenced, or does not
    /// know is NOT in the answer (it is asked). The default knows nothing.
    var heldElsewhere: @Sendable (_ paths: Set<String>) async -> Set<String> = { _ in [] }
    /// The paths the project's replicated lock fold shows held by THIS device's own implicit holder
    /// (`HydrangeaImplicitFoldCheck.heldBy`): true for a path held under the per-project holder, false
    /// under a per-path one. Nil: the fold cannot be read now, nothing may be concluded from it. The
    /// default (nil) turns the fold-reading half of `settle` off.
    var heldByMe: @Sendable () async -> [String: Bool]? = { nil }
    /// How long the fold is given to catch up before it is believed about a path (`settle`): the
    /// replicated ledger reaches a device within seconds when connected, and a fold read BEFORE
    /// this much time has passed since the last answer about a path proves nothing about it.
    var foldGrace: TimeInterval = 60
    var now: @Sendable () -> Date = { Date() }
    /// A parked path is really asked at least this often, whatever the fold says.
    var retryBackstop: TimeInterval = 30
    /// Asks in flight at once over the wire.
    var window: Int = 16
    let asks = HydrangeaImplicitAskLog()
    let grants = HydrangeaImplicitGrantLog()

    static func holder(device: String, path: String) -> String {
        HydrangeaImplicitLockHolder.name(device: device, path: path)
    }

    /// This device's per-project holder for this port's project.
    var sharedHolder: String {
        HydrangeaImplicitLockHolder.shared(device: deviceID, project: projectUUID)
    }

    func tryAcquire(paths: [String]) async -> [String: ImplicitLockOutcome] {
        var seen = Set<String>()
        let unique = paths.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else { return [:] }
        grants.enter(unique)
        defer { grants.leave(unique) }
        // A stray release of one of these paths that is on its way is waited for: an ask that went
        // out beside it could be granted and then freed by that release, under a client that
        // believes it holds the path (review F2). `enter` above keeps a NEW stray release off these
        // paths, so the gates seen here are all there will be.
        while !Task.isCancelled, let gate = grants.releaseGates(covering: unique).first {
            await gate.wait()
        }
        // Cancelled while waiting: nothing was asked, nothing is granted.
        if Task.isCancelled && !grants.releaseGates(covering: unique).isEmpty {
            return Dictionary(uniqueKeysWithValues: unique.map { ($0, ImplicitLockOutcome.unavailable) })
        }
        await settleStrays(excluding: Set(unique))
        guard let authority = await remoteAuthority() else {
            var local = await acquireLocally(unique)
            // A grant revoked before its answer (this host was superseded while the record was
            // written) is asked of the successor, once: the normal remote flow from there on.
            let revoked = unique.filter { local[$0] == .unavailable }
            if !revoked.isEmpty {
                if let successor = await remoteAuthority() {
                    for (path, outcome) in await askOverWire(revoked, successor) { local[path] = outcome }
                } else {
                    for path in revoked { local[path] = .denied }
                }
            }
            return local
        }

        var result: [String: ImplicitLockOutcome] = [:]
        let at = now()
        let recentlyDenied = unique.filter {
            guard let last = asks.lastDenied($0) else { return false }
            let age = at.timeIntervalSince(last)
            return age >= 0 && age < retryBackstop  // a wall clock stepped back never suppresses
        }
        if !recentlyDenied.isEmpty {
            let held = await heldElsewhere(Set(recentlyDenied))
            for path in recentlyDenied where held.contains(path) { result[path] = .denied }
        }
        let candidates = unique.filter { result[$0] == nil }
        for (path, outcome) in await askOverWire(candidates, authority) { result[path] = outcome }
        return result
    }

    func release(paths: [String]) async {
        asks.forget(paths)
        guard !paths.isEmpty else { return }
        grants.enter(paths)
        defer { grants.leave(paths) }
        // Each path goes back under the name its grant was made with (the shape). A path with no
        // record (a hold this port never saw granted) is released under the names the authority
        // NOW would know: both, when this host is it.
        var items: [ReleaseItem] = []
        var unknown: [String] = []
        for path in paths {
            if let grant = grants.grant(for: path) {
                items.append(ReleaseItem(
                    path: path, shared: grant.shared, local: grant.authority == nil,
                    grantedBy: grant.authority))
            } else {
                unknown.append(path)
            }
        }
        if !unknown.isEmpty {
            if let authority = await remoteAuthority() {
                let shared = (await wireCapability(authority)) == true
                for path in unknown { items.append(ReleaseItem(path: path, shared: shared, local: false, grantedBy: nil)) }
            } else {
                for path in unknown {
                    items.append(ReleaseItem(path: path, shared: true, local: true, grantedBy: nil))
                    items.append(ReleaseItem(path: path, shared: false, local: true, grantedBy: nil))
                }
            }
        }
        // A cancelled caller still gives EVERYTHING back (review F4): teardown runs cancelled.
        let confirmed = await deliverRelease(items)
        grants.forget(Array(confirmed))
        var pending: [String: Bool] = [:]
        for item in items where !confirmed.contains(item.path) { pending[item.path] = item.shared }
        if !pending.isEmpty { grants.markReleasePending(pending, at: now()) }
    }

    /// One path to give back: under which holder name, and whether the grant was made on this
    /// host's own engine (a hold that may still stand there after the authority moved).
    private struct ReleaseItem {
        let path: String
        let shared: Bool
        let local: Bool
        /// The device that granted it, when that was another host: after a handover it may still
        /// hold the path in its own engine (it is told too, best effort).
        let grantedBy: String?
    }

    /// Gives `items` back to the project's authority AS IT IS NOW (review F3), under the holder name
    /// each was granted with. This host's own engine when this host is the authority; otherwise the
    /// authority's device over the wire (one `released` record per request of up to 256 paths for
    /// the shared holder). The authority that made a grant is not asked: after a handover the
    /// successor holds the lock (replayed from the replicated fold) and only it can free it; a
    /// grant made on this host's own engine is also taken out of that engine, which stays quiet
    /// (its record is dropped when this host is no longer the authority). Returns the paths the
    /// release is confirmed for: a path whose release could not be delivered is not in it. The host
    /// that made a grant, when it is not the authority any more, is also told, best effort: its
    /// own engine may still show the hold, and a host that becomes the authority again must not
    /// find it there. Its answer confirms nothing.
    private func deliverRelease(_ items: [ReleaseItem]) async -> Set<String> {
        guard !items.isEmpty else { return [] }
        let device = deviceID
        let holder = sharedHolder
        var confirmed = Set(items.map(\.path))
        func releaseLocally(_ subset: [ReleaseItem]) async {
            let shared = subset.filter(\.shared).map(\.path)
            if !shared.isEmpty { await engine.release(SessionID(rawValue: holder), paths: shared) }
            for item in subset where !item.shared {
                await engine.releaseAll(SessionID(rawValue: Self.holder(device: device, path: item.path)))
            }
        }
        let authority = await remoteAuthority()
        if let authority {
            await releaseLocally(items.filter(\.local))
            let shared = items.filter(\.shared).map(\.path)
            let perPath = items.filter { !$0.shared }.map(\.path)
            let doneShared = await pipelined(Self.chunks(of: shared), stopOnCancel: false) { chunk in
                await self.wireReleasePaths(holder, chunk, authority)
            }
            for (chunk, ok) in doneShared where !ok { confirmed.subtract(chunk) }
            let donePerPath = await pipelined(perPath, stopOnCancel: false) { path in
                await self.wireRelease(Self.holder(device: device, path: path), authority)
            }
            for (path, ok) in donePerPath where !ok { confirmed.remove(path) }
        } else {
            await releaseLocally(items)
        }
        // The hosts that granted and are not the authority now.
        var former: [String: [ReleaseItem]] = [:]
        for item in items {
            if let host = item.grantedBy, host != authority { former[host, default: []].append(item) }
        }
        for (host, group) in former {
            let sharedPaths = group.filter(\.shared).map(\.path)
            _ = await pipelined(Self.chunks(of: sharedPaths), stopOnCancel: false) { chunk in
                await self.wireReleasePaths(holder, chunk, host)
            }
            _ = await pipelined(group.filter { !$0.shared }.map(\.path), stopOnCancel: false) { path in
                await self.wireRelease(Self.holder(device: device, path: path), host)
            }
        }
        return confirmed
    }

    /// The holder this host's own engine knows for `path`: the device of another Mac's implicit
    /// lock, or the session. Nil when another host is the authority (the lock wire's decision
    /// names no holder) or nobody holds it.
    func holder(of path: String) async -> String? {
        guard await remoteAuthority() == nil else { return nil }
        let state = await engine.state(in: domain)
        guard let holder = state.holders.first(where: { $0.paths.contains(path) })?.session.rawValue
        else { return nil }
        // An implicit holder names the device (either shape); a session is named by its id.
        return HydrangeaImplicitLockHolder.device(of: holder) ?? holder
    }

    static func chunks(of paths: [String]) -> [[String]] {
        let size = HydrangeaLockTryLimits.maxPaths
        return stride(from: 0, to: paths.count, by: size).map {
            Array(paths[$0..<min($0 + size, paths.count)])
        }
    }

    /// The port's own periodic duty, run by `HydrangeaImplicitSettleLoop` whether or not the user is
    /// editing (review R2-F3a: a release owed by an idle device was retried only by the next call on
    /// the port, and an authority that never expires a connected device's holds kept the path locked
    /// for as long as the device was online):
    /// 1. when the fold can be read, `reconcile` it against what this port believes (adopt a hold
    ///    the fold shows under this device's holder that nothing here accounts for; settle an owed
    ///    release the fold shows is not held), the fold's lag allowed for by `foldGrace`;
    /// 2. release what is owed (`settleStrays`), each path spaced by its own backoff.
    /// Nothing owed and no fold read: a counter check. A fold read costs one `lockFold` of the
    /// project (a head comparison when the chain has not moved).
    func settle() async {
        if let foldHeld = await heldByMe() {
            _ = grants.reconcile(
                foldHeld: foldHeld, inFlight: asks.inFlightPaths, at: now(), grace: foldGrace)
        }
        await settleStrays(excluding: [])
    }

    /// Releases the holds this port is unsure of (an answer that may have been lost, a release that
    /// was not confirmed) and that no call is deciding now: `excluding` are the paths of the call in
    /// progress (its own ask settles them: the host answers a path its holder already holds as
    /// granted), and a path being asked by another call is left alone. Each goes to the authority
    /// of this moment (`deliverRelease`), is marked as being released while that is on its way (an
    /// ask of it waits: `tryAcquire`), and is forgotten only if it is still the uncertain entry that
    /// was released. An unconfirmed one is tried again by a later call, further and further apart
    /// (`HydrangeaImplicitGrantLog.strayDelay`): an authority that is gone costs one release per
    /// delay, not one per call.
    private func settleStrays(excluding: Set<String>) async {
        guard grants.uncertainCount > 0 else { return }
        guard let batch = grants.takeStrays(
            at: now(), busy: { excluding.contains($0) || asks.isInFlight($0) })
        else { return }
        let items = batch.items.map {
            ReleaseItem(
                path: $0.path, shared: $0.grant.shared, local: $0.grant.authority == nil,
                grantedBy: $0.grant.authority)
        }
        let confirmed = await deliverRelease(items)
        grants.finishStrays(batch, confirmed: confirmed)
    }

    /// Asks the authority for each of `candidates` over the wire. A path another call is asking
    /// right now is answered "denied" (fail closed; that call's own caller gets the real answer). A
    /// denied answer is noted for the retry backstop; a granted or unavailable one clears the note
    /// (an `unavailable` ask never reached the authority and must not delay the next try).
    ///
    /// The authority's CURRENT connection decides how: one batched request per chunk when its
    /// Welcome announced `canTryAcquireLocks`, one acquire per path when it did not, nothing at all
    /// when there is no live connection (every path `unavailable`).
    private func askOverWire(
        _ candidates: [String], _ authority: String
    ) async -> [(String, ImplicitLockOutcome)] {
        guard !candidates.isEmpty else { return [] }
        let asked: [(String, ImplicitLockOutcome?)]
        switch await wireCapability(authority) {
        case nil:
            return candidates.map { ($0, .unavailable) }
        case true?:
            asked = await askBatched(candidates, authority)
        case false?:
            asked = await askPerPath(candidates, authority)
        }
        var answers: [(String, ImplicitLockOutcome)] = []
        var denied: [String] = []
        var cleared: [String] = []
        for (path, outcome) in asked {
            switch outcome {
            case nil:
                answers.append((path, .denied))
            case .denied?:
                answers.append((path, .denied))
                denied.append(path)
            case let answer?:
                answers.append((path, answer))
                cleared.append(path)
            }
        }
        asks.recordDenied(denied, at: now(), expiring: retryBackstop * 2)
        asks.forget(cleared)
        return answers
    }

    /// Today's flow, against a host that did not announce the batched request: one acquire per
    /// path under the per-path holder, `window` at a time. `nil`: another call was asking this path
    /// when this one got to it (answered denied and NOT noted as a denial). The in-flight mark is
    /// taken when the ask starts and dropped when it is answered, so a cancelled caller never leaves
    /// a mark behind.
    private func askPerPath(
        _ candidates: [String], _ authority: String
    ) async -> [(String, ImplicitLockOutcome?)] {
        let device = deviceID
        return await pipelined(candidates, stopOnCancel: true) { path in
            guard !self.asks.begin([path]).isEmpty else { return nil }
            let outcome = await self.acquireOverWire(
                Self.holder(device: device, path: path), path, authority)
            self.asks.end(path)
            switch outcome {
            case .granted: self.grants.note([path], shared: false, authority: authority, certain: true, at: self.now())
            case .denied, .unavailable: break
            }
            return outcome
        }
    }

    /// One batched request per chunk of `HydrangeaLockTryLimits.maxPaths` paths, the chunks
    /// pipelined. A decision names every path it decided: `granted`, or `denied`; a path in neither
    /// (the host did not decide it) is `unavailable`. A refusal means nothing was taken (the host
    /// answers one only when nothing of the request is held): `notPermitted` is a denial, the others
    /// say the host is not the authority now (`unavailable`: the next ask re-resolves it).
    /// No decision (a lost connection, a timeout) is `unavailable` for these paths, which are noted
    /// UNCERTAIN: the host may have granted them, and the next ask of one settles it (the request is
    /// idempotent under one holder); one nobody asks again is released by `settleStrays`.
    private func askBatched(
        _ candidates: [String], _ authority: String
    ) async -> [(String, ImplicitLockOutcome?)] {
        let holder = sharedHolder
        let chunks = Self.chunks(of: candidates)
        let answered = await pipelined(
            chunks, stopOnCancel: true
        ) { chunk in
            let fresh = self.asks.begin(chunk)
            let freshSet = Set(fresh)
            var out: [(String, ImplicitLockOutcome?)] = chunk.filter { !freshSet.contains($0) }
                .map { ($0, nil) }
            guard !fresh.isEmpty else { return out }
            let decision = await self.wireTry(holder, fresh, authority)
            for path in fresh { self.asks.end(path) }
            guard let decision else {
                self.grants.note(fresh, shared: true, authority: authority, certain: false, at: self.now())
                for path in fresh { out.append((path, .unavailable)) }
                return out
            }
            if let refusal = decision.refusal {
                // Nothing was taken. A refusal that says "this host is not (or no longer) the
                // authority" or "this authority is closing" is no verdict on the paths: the ask is
                // `unavailable`, so the next one re-resolves the authority at once instead of being
                // held back by the denial backstop (review note ii). Only a refusal of the
                // request itself (not permitted) is a denial.
                let outcome: ImplicitLockOutcome
                switch refusal {
                case .notAuthority, .closing, .staleEpoch, .tooManyPaths: outcome = .unavailable
                case .notPermitted: outcome = .denied
                }
                for path in fresh { out.append((path, outcome)) }
                return out
            }
            let granted = Set(decision.granted)
            let denied = Set(decision.denied)
            var taken: [String] = []
            for path in fresh {
                let normalized = HydrangeaImplicitLockHolder.normalizedPath(path)
                if granted.contains(normalized) {
                    taken.append(path)
                    out.append((path, .granted))
                } else if denied.contains(normalized) {
                    out.append((path, .denied))
                } else {
                    out.append((path, .unavailable))
                }
            }
            if !taken.isEmpty {
                self.grants.note(taken, shared: true, authority: authority, certain: true, at: self.now())
            }
            return out
        }
        return answered.flatMap { $0.1 }
    }

    /// Runs `body` for each item with at most `window` in flight and returns every answer.
    ///
    /// Each body runs in its OWN unstructured task, so cancelling the caller never cancels a request
    /// that is already on the wire and never discards its answer: a grant that arrives after the
    /// cancel is still returned (and so owned by the caller, which releases it). With `stopOnCancel`
    /// a cancelled caller stops STARTING new items (the items it did not start have no answer); a
    /// release passes false, so a cancelled teardown still releases everything.
    private func pipelined<Item: Sendable, T: Sendable>(
        _ items: [Item], stopOnCancel: Bool, _ body: @escaping @Sendable (Item) async -> T
    ) async -> [(Item, T)] {
        let width = max(1, window)
        return await withTaskGroup(of: (Item, T).self) { group in
            var next = 0
            func launch() {
                guard next < items.count, !(stopOnCancel && Task.isCancelled) else { return }
                let item = items[next]
                next += 1
                group.addTask { (item, await Task { await body(item) }.value) }
            }
            for _ in 0..<min(width, items.count) { launch() }
            var out: [(Item, T)] = []
            while let answer = await group.next() {
                out.append(answer)
                launch()
            }
            return out
        }
    }

    /// The whole request is ONE engine call under the per-project holder: every path is decided in
    /// one atomic turn, it never waits and never parks, and what it grants is ONE ledger record. The
    /// answer waits for the engine's ledger chain (that record) once and then checks that each
    /// granted path is still held: a host superseded while the record was written drops it and
    /// revokes the grant (`HydrangeaLockAuthority.revokeAfterDroppedAppend`), and such a path answers
    /// `.unavailable` (the caller asks the successor).
    private func acquireLocally(_ paths: [String]) async -> [String: ImplicitLockOutcome] {
        var result: [String: ImplicitLockOutcome] = [:]
        let holder = SessionID(rawValue: sharedHolder)
        let answer = await engine.tryAcquire(holder, domain: domain, files: paths)
        var granted: [String] = []
        for path in paths {
            if answer[path] == true { granted.append(path) } else { result[path] = .denied }
        }
        if !granted.isEmpty {
            await engine.ledgerQuiesce()
            let held = Set(await engine.heldPaths(holder))
            var kept: [String] = []
            for path in granted {
                if held.contains(HydrangeaImplicitLockHolder.normalizedPath(path)) {
                    result[path] = .granted
                    kept.append(path)
                } else {
                    result[path] = .unavailable
                }
            }
            if !kept.isEmpty { grants.note(kept, shared: true, authority: nil, certain: true, at: now()) }
        }
        return result
    }

    private func acquireOverWire(
        _ holder: String, _ path: String, _ authority: String
    ) async -> ImplicitLockOutcome {
        let queued = QueuedSignal()
        let finished = QueuedSignal()
        let acquire = Task { () -> HydrangeaLockDecisionMsg.Outcome? in
            let outcome = await wireAcquire(holder, path, authority) { queued.fire() }
            finished.fire()
            return outcome
        }
        // Whichever comes first: the answer, or the authority saying the path is taken (queued).
        // The acquire itself is not a child of the race (it only ends when released).
        let answeredFirst = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await finished.wait(); return true }
            group.addTask { await queued.wait(); return false }
            let first = await group.next() ?? true
            group.cancelAll()
            return first
        }
        if answeredFirst {
            switch await acquire.value {
            case .granted?: return .granted
            case nil: return .unavailable
            default: return .denied
            }
        }
        // Queued behind another holder: take the wait back, so nothing grants it later.
        _ = await wireRelease(holder, authority)
        _ = await acquire.value
        return .denied
    }
}

/// The timer of the port's own duty (`HydrangeaNodeImplicitLockPort.settle`): every `interval` of
/// the node's clock, whether or not anything is being edited. It ends when it is released (the
/// `ImplicitPathLocks` it was made for holds it, so it goes with them) or on `stop()`. It never
/// outlives its owner by more than the pass that is running, and never holds the owner: it captures
/// the port, which holds no reference to the locks.
final class HydrangeaImplicitSettleLoop: @unchecked Sendable {
    /// The pause between two passes. Short enough that the first retry of an owed release (5 s)
    /// is not held back by more than one pass; the work per pass is a counter check and one fold read.
    static let interval: Duration = .seconds(5)

    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private let passes = HydrangeaImplicitPassCounter()

    /// Passes completed so far (tests).
    var completedPasses: Int { passes.value }

    init(
        port: HydrangeaNodeImplicitLockPort, interval: Duration = HydrangeaImplicitSettleLoop.interval,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        let passes = passes
        let started = Task {
            while !Task.isCancelled {
                do { try await sleep(interval) } catch { return }
                if Task.isCancelled { return }
                await port.settle()
                passes.bump()
            }
        }
        lock.withLock { task = started }
    }

    func stop() { lock.withLock { task }?.cancel() }

    deinit { task?.cancel() }
}

final class HydrangeaImplicitPassCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// A one-shot signal: `wait` returns once `fire` has been called, or the waiting task is cancelled.
final class QueuedSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?

    func fire() {
        lock.lock()
        fired = true
        let continuation = waiter
        waiter = nil
        lock.unlock()
        continuation?.resume()
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if fired || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            let continuation = waiter
            waiter = nil
            lock.unlock()
            continuation?.resume()
        }
    }
}
