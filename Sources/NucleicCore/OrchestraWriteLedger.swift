import Foundation

// The Orchestra write-scope ledger (LOCKING §11.8).
//
// An Orchestra supervisor fans work out to workers that all write into ITS checkout, under locks IT
// holds (LOCKING §11.1). The only thing keeping two workers off the same lines is the per-worker
// `files` scope the supervisor writes at dispatch (§11.2). That used to live in two places: the
// supervisor's own context window, which compaction rewrites and inattention loses — so a section
// could be handed to two workers — and `AppStore`'s private scope map, which the supervisor could
// neither read back nor check a new assignment against.
//
// This type is the single, structured record both of them now use. Every scope change — at spawn, on
// re-bind, from `nucleic_update_worker`, from a `nucleic_reply_to_worker` grant — goes through
// `conflicts(...)` before it lands, so an overlapping assignment is refused with the current owner
// named, and the supervisor can ask for the table at any time (`nucleic_scope_ledger`).
//
// It is a plain value type with no store, lock manager, or session knowledge, so the rules are
// testable on their own; `AppStore` owns the one live instance and does the lock acquisition.

/// One worker's row: who it is, what it was dispatched for, and the files it owns.
public struct OrchestraLedgerEntry: Sendable, Equatable {
    public let workerID: SessionID
    /// The supervisor chat that dispatched the worker (and holds its locks). Claims only ever
    /// conflict within one supervisor: two supervisors' fan-outs contend through the ordinary lock
    /// system, not through this table.
    public let supervisorID: SessionID
    public let task: String
    public var scope: [OrchestraFileScope]

    /// A worker with nothing claimed may write nothing. Unlike the pre-ledger behavior, where an
    /// empty scope meant "unrestricted", an empty claim is the read-only declaration.
    public var isReadOnly: Bool { scope.isEmpty }

    public init(
        workerID: SessionID, supervisorID: SessionID, task: String, scope: [OrchestraFileScope]
    ) {
        self.workerID = workerID
        self.supervisorID = supervisorID
        self.task = task
        self.scope = scope
    }
}

/// One proposed claim that collides with a claim another worker already holds.
public struct OrchestraLedgerConflict: Sendable, Equatable {
    /// The path the new assignment asked for.
    public let requestedPath: String
    public let ownerWorkerID: SessionID
    public let ownerTask: String
    /// The owner's claim that overlaps it — it may be a directory containing the requested file,
    /// or a file inside the requested directory.
    public let ownerPath: String
    public let ownerRegion: String?
}

/// A refused ledger change, phrased for the supervisor that has to act on it.
public struct OrchestraLedgerFailure: Error, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

public struct OrchestraWriteLedger: Sendable, Equatable {
    public private(set) var entries: [SessionID: OrchestraLedgerEntry] = [:]
    /// Insertion order, so a listing reads in dispatch order rather than hash order.
    private var order: [SessionID] = []

    public init() {}

    // MARK: Reading

    public func entry(for worker: SessionID) -> OrchestraLedgerEntry? { entries[worker] }

    /// `supervisor`'s rows, in the order the workers were dispatched.
    public func entries(of supervisor: SessionID) -> [OrchestraLedgerEntry] {
        order.compactMap { entries[$0] }.filter { $0.supervisorID == supervisor }
    }

    // MARK: Sharing rules

    /// Whether two overlapping claims may coexist: both opted in with `shared`, and both said which
    /// region of the file is theirs. A whole-file claim can never be shared, because "the whole
    /// file" and "the whole file" is exactly the double assignment this ledger exists to stop.
    public static func canShare(_ a: OrchestraFileScope, _ b: OrchestraFileScope) -> Bool {
        a.shared && b.shared && hasRegion(a) && hasRegion(b)
    }

    private static func hasRegion(_ scope: OrchestraFileScope) -> Bool {
        scope.region?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// A problem with the *shape* of a proposed scope, independent of anyone else's claims: `shared`
    /// without a `region` says "let someone else in" without saying where, which is a claim nobody
    /// could keep.
    public static func shapeProblem(in scope: [OrchestraFileScope]) -> String? {
        let bad = scope.filter { $0.shared && !hasRegion($0) }.map(\.path)
        guard !bad.isEmpty else { return nil }
        return "`shared:true` needs a `region` saying which part of the file this worker owns: "
            + bad.map { "`\($0)`" }.joined(separator: ", ") + "."
    }

    // MARK: Conflicts

    /// The claims already held (by `supervisor`'s other workers) that `proposing` would collide with.
    /// `excluding` names workers whose current claims don't count — the worker being re-scoped, so a
    /// worker never conflicts with itself, and the source of a transfer.
    public func conflicts(
        supervisor: SessionID, proposing: [OrchestraFileScope],
        excluding: Set<SessionID> = []
    ) -> [OrchestraLedgerConflict] {
        var found: [OrchestraLedgerConflict] = []
        for owner in entries(of: supervisor) where !excluding.contains(owner.workerID) {
            for held in owner.scope {
                let heldPath = ConflictDetector.normalize(held.path)
                for wanted in proposing {
                    let wantedPath = ConflictDetector.normalize(wanted.path)
                    guard ConflictDetector.pathsOverlap(heldPath, wantedPath),
                        !Self.canShare(wanted, held)
                    else { continue }
                    found.append(
                        OrchestraLedgerConflict(
                            requestedPath: wanted.path, ownerWorkerID: owner.workerID,
                            ownerTask: owner.task, ownerPath: held.path,
                            ownerRegion: held.region))
                }
            }
        }
        return found
    }

    /// Text for a refused assignment: who owns what, and the three ways forward.
    public static func message(for conflicts: [OrchestraLedgerConflict]) -> String {
        guard !conflicts.isEmpty else { return "" }
        let lines = conflicts.map { c -> String in
            let region = c.ownerRegion.map { " (\($0))" } ?? " (the whole file)"
            let overlap =
                ConflictDetector.normalize(c.requestedPath) == ConflictDetector.normalize(c.ownerPath)
                ? "`\(c.requestedPath)`"
                : "`\(c.requestedPath)` (overlaps their `\(c.ownerPath)`)"
            return "- \(overlap) is owned by worker \(c.ownerWorkerID.rawValue) “\(c.ownerTask)”\(region)"
        }
        return """
            Not assigned — these files already belong to another worker:

            \(lines.joined(separator: "\n"))

            Pick one: wait for that worker to finish (`nucleic_supervise`) and dispatch this task \
            afterwards; move the files over with `nucleic_scope_ledger` {action:"transfer"} (or free \
            them with {action:"release"}) if the earlier assignment was wrong; or, for two workers \
            that genuinely edit different parts of one file, set `shared:true` and a distinct \
            `region` on BOTH workers' entries. Call `nucleic_scope_ledger` {action:"list"} to see \
            the whole table.
            """
    }

    // MARK: Writing

    /// Record (or replace) a worker's claim. Callers check `conflicts(...)` first; this does not.
    public mutating func claim(
        worker: SessionID, supervisor: SessionID, task: String, scope: [OrchestraFileScope]
    ) {
        if entries[worker] == nil { order.append(worker) }
        entries[worker] = OrchestraLedgerEntry(
            workerID: worker, supervisorID: supervisor, task: task, scope: scope)
    }

    /// Replace the scope of an existing worker, keeping its place in the table.
    public mutating func setScope(worker: SessionID, scope: [OrchestraFileScope]) {
        entries[worker]?.scope = scope
    }

    /// Move a reservation made under a placeholder id to the real worker id once the session exists.
    /// The reservation is taken BEFORE the (suspending) session creation so a second dispatch in
    /// flight cannot pass its conflict check against a table that doesn't contain the first yet.
    public mutating func rekey(from placeholder: SessionID, to worker: SessionID) {
        guard var entry = entries.removeValue(forKey: placeholder) else { return }
        entry = OrchestraLedgerEntry(
            workerID: worker, supervisorID: entry.supervisorID, task: entry.task,
            scope: entry.scope)
        entries[worker] = entry
        if let index = order.firstIndex(of: placeholder) {
            order[index] = worker
        } else {
            order.append(worker)
        }
    }

    public mutating func remove(worker: SessionID) {
        guard entries.removeValue(forKey: worker) != nil else { return }
        order.removeAll { $0 == worker }
    }

    public mutating func removeAll(supervisor: SessionID) {
        let gone = entries.values.filter { $0.supervisorID == supervisor }.map(\.workerID)
        for worker in gone { remove(worker: worker) }
    }

    // MARK: Maintenance (release / transfer)

    /// `scope` split by the requested `paths`: the claims wholly inside a request, the claims that
    /// are BROADER than a request (a directory claim when one file of it was named), and the
    /// requests that matched nothing.
    private static func split(
        _ scope: [OrchestraFileScope], by paths: [String]
    ) -> (covered: [OrchestraFileScope], broader: [OrchestraFileScope], unmatched: [String]) {
        var covered: [OrchestraFileScope] = []
        var broader: [OrchestraFileScope] = []
        var unmatched: [String] = []
        for requested in paths {
            let wanted = ConflictDetector.normalize(requested)
            var matched = false
            for claim in scope {
                let held = ConflictDetector.normalize(claim.path)
                guard ConflictDetector.pathsOverlap(held, wanted) else { continue }
                matched = true
                // Overlap with `held` at or below `wanted` is a claim the request fully names;
                // overlap with `held` strictly above it is a broader claim only part of which was.
                if held == wanted || held.hasPrefix(wanted + "/") {
                    if !covered.contains(claim) { covered.append(claim) }
                } else if !broader.contains(claim) {
                    broader.append(claim)
                }
            }
            if !matched { unmatched.append(requested) }
        }
        return (covered, broader, unmatched)
    }

    private func splitProblem(
        worker: OrchestraLedgerEntry,
        split: (covered: [OrchestraFileScope], broader: [OrchestraFileScope], unmatched: [String])
    ) -> OrchestraLedgerFailure? {
        if !split.unmatched.isEmpty {
            return OrchestraLedgerFailure(
                "Worker \(worker.workerID.rawValue) “\(worker.task)” holds no claim on "
                    + split.unmatched.map { "`\($0)`" }.joined(separator: ", ")
                    + ". Its claims: \(worker.scope.map(\.path).joined(separator: ", ")).")
        }
        if !split.broader.isEmpty {
            return OrchestraLedgerFailure(
                "Worker \(worker.workerID.rawValue) “\(worker.task)” holds "
                    + split.broader.map { "`\($0.path)`" }.joined(separator: ", ")
                    + ", which is broader than what you named. A claim moves or frees whole: name "
                    + "that exact path, or re-claim the narrower piece with `nucleic_update_worker` "
                    + "(`scope_mode:\"replace\"`).")
        }
        return nil
    }

    /// Drop `paths` from `worker`'s claim. Returns what was removed. The worker keeps whatever else
    /// it held; releasing all of it leaves a read-only worker.
    public mutating func release(
        worker: SessionID, paths: [String]
    ) -> Result<[OrchestraFileScope], OrchestraLedgerFailure> {
        guard let entry = entries[worker] else {
            return .failure(OrchestraLedgerFailure("No ledger row for worker \(worker.rawValue)."))
        }
        guard !paths.isEmpty else {
            return .failure(OrchestraLedgerFailure("Name the `paths` to release."))
        }
        let split = Self.split(entry.scope, by: paths)
        if let problem = splitProblem(worker: entry, split: split) { return .failure(problem) }
        entries[worker]?.scope.removeAll { split.covered.contains($0) }
        return .success(split.covered)
    }

    /// Move `paths` from one worker's claim to another's, atomically: the receiver's new claims are
    /// checked against everyone EXCEPT the source, whose claims are the ones leaving. Returns what
    /// moved. Nothing changes on failure.
    public mutating func transfer(
        paths: [String], from source: SessionID, to target: SessionID
    ) -> Result<[OrchestraFileScope], OrchestraLedgerFailure> {
        guard let from = entries[source], let to = entries[target] else {
            return .failure(
                OrchestraLedgerFailure(
                    "Both workers need a ledger row (a worker's row ends when its run does)."))
        }
        guard from.supervisorID == to.supervisorID else {
            return .failure(OrchestraLedgerFailure("Those workers belong to different supervisors."))
        }
        guard source != target else {
            return .failure(OrchestraLedgerFailure("`worker_id` and `to_worker_id` are the same worker."))
        }
        guard !paths.isEmpty else {
            return .failure(OrchestraLedgerFailure("Name the `paths` to transfer."))
        }
        let split = Self.split(from.scope, by: paths)
        if let problem = splitProblem(worker: from, split: split) { return .failure(problem) }
        let clashes = conflicts(
            supervisor: from.supervisorID, proposing: split.covered,
            excluding: [source, target])
        guard clashes.isEmpty else {
            return .failure(OrchestraLedgerFailure(Self.message(for: clashes)))
        }
        entries[source]?.scope.removeAll { split.covered.contains($0) }
        var merged = to.scope
        for claim in split.covered {
            let key = ConflictDetector.normalize(claim.path)
            if let index = merged.firstIndex(where: { ConflictDetector.normalize($0.path) == key }) {
                merged[index] = claim
            } else {
                merged.append(claim)
            }
        }
        entries[target]?.scope = merged
        return .success(split.covered)
    }

    /// Who owns each of `paths` right now, for a dry-run "can I hand this out?" check.
    public func owners(
        of paths: [String], supervisor: SessionID
    ) -> [(path: String, owners: [(entry: OrchestraLedgerEntry, claim: OrchestraFileScope)])] {
        paths.map { requested in
            let wanted = ConflictDetector.normalize(requested)
            var owners: [(entry: OrchestraLedgerEntry, claim: OrchestraFileScope)] = []
            for entry in entries(of: supervisor) {
                for claim in entry.scope
                where ConflictDetector.pathsOverlap(ConflictDetector.normalize(claim.path), wanted) {
                    owners.append((entry, claim))
                }
            }
            return (requested, owners)
        }
    }
}

// MARK: - The `nucleic_scope_ledger` tool

/// What a supervisor can do with its ledger (`nucleic_scope_ledger`'s `action`).
public enum OrchestraLedgerAction: String, Sendable, Equatable {
    /// The whole table: every live worker, its task, its claims, and where each claim's lock stands.
    case list
    /// Dry run: who owns (or would collide with) these paths — before dispatching.
    case check
    /// Free paths from a worker's claim so another assignment can take them.
    case release
    /// Move paths from one worker's claim to another's in one step.
    case transfer
}

public struct OrchestraLedgerRequest: Sendable, Equatable {
    public let action: OrchestraLedgerAction
    /// `release`: the owner. `transfer`: the worker giving the paths up.
    public let workerID: SessionID?
    /// `transfer`: the worker receiving them.
    public let toWorkerID: SessionID?
    public let paths: [String]

    public init(
        action: OrchestraLedgerAction, workerID: SessionID? = nil, toWorkerID: SessionID? = nil,
        paths: [String] = []
    ) {
        self.action = action
        self.workerID = workerID
        self.toWorkerID = toWorkerID
        self.paths = paths
    }
}

public enum OrchestraLedgerResult: Sendable, Equatable {
    case ok(JSONValue)
    case denied(message: String)

    public func wireJSON() -> String {
        switch self {
        case .ok(let payload):
            guard case .object(var object) = payload else { return payload.canonicalString() }
            object["ok"] = .bool(true)
            return JSONValue.object(object).canonicalString()
        case .denied(let message):
            return JSONValue.object([
                "ok": .bool(false),
                "message": .string(message),
            ]).canonicalString()
        }
    }
}
