import Foundation
import HydrangeaProtocol

// Deterministic lineage derivation (§10.8). A mirror is frequently *partial* — a viewer holds a
// supervisor row whose spawned children are on another owner, or a child whose parent has been
// archived away — so the shapes below are repaired rather than trusted, and the repair is a pure
// function of the row set: same rows in, same tree out, whatever order they arrived in.

/// Sibling and pool order: creation time when the owner advertises one, last activity otherwise,
/// then the raw id so ties never depend on arrival order.
@usableFromInline
func hydrangeaProjectionOrderPrecedes(_ lhs: SessionSummary, _ rhs: SessionSummary) -> Bool {
    let left = lhs.createdAt ?? lhs.updatedAt
    let right = rhs.createdAt ?? rhs.updatedAt
    if left != right { return left < right }
    return lhs.sessionID.rawValue < rhs.sessionID.rawValue
}

struct HydrangeaProjectionEdgeRepair {
    var parentBySession: [SessionID: SessionID] = [:]
    var childrenBySession: [SessionID: [SessionID]] = [:]
    var diagnostics: [HydrangeaProjectionDiagnostic] = []
}

enum HydrangeaProjectionDerivation {
    /// Repair one advertised parent relation into an acyclic forest.
    ///
    /// - A self-edge is dropped outright.
    /// - A parent that is not among these rows is dropped, leaving the child a navigation root.
    /// - A closed chain is cut above its lexicographically lowest `SessionID.rawValue`, which is
    ///   the only choice independent of iteration order.
    static func repairEdges(
        sessions: [SessionSummary],
        orderedIDs: [SessionID],
        parentOf: (SessionSummary) -> SessionID?,
        reportMissingParent: Bool
    ) -> HydrangeaProjectionEdgeRepair {
        var repair = HydrangeaProjectionEdgeRepair()
        let present = Set(sessions.map(\.sessionID))
        var candidates: [SessionID: SessionID] = [:]

        for summary in sessions {
            guard let parent = parentOf(summary) else { continue }
            let child = summary.sessionID
            if parent == child {
                repair.diagnostics.append(
                    HydrangeaProjectionDiagnostic(session: child, kind: .selfParent))
                continue
            }
            guard present.contains(parent) else {
                if reportMissingParent {
                    repair.diagnostics.append(
                        HydrangeaProjectionDiagnostic(
                            session: child, kind: .missingParent(parent: parent)))
                }
                continue
            }
            candidates[child] = parent
        }

        var settled: Set<SessionID> = []
        for node in orderedIDs {
            guard !settled.contains(node) else { continue }
            var path: [SessionID] = []
            var positionInPath: [SessionID: Int] = [:]
            var cursor: SessionID? = node
            while let current = cursor {
                if let start = positionInPath[current] {
                    let members = Array(path[start...])
                    let cut = members.min { $0.rawValue < $1.rawValue } ?? current
                    candidates.removeValue(forKey: cut)
                    repair.diagnostics.append(
                        HydrangeaProjectionDiagnostic(
                            session: cut,
                            kind: .cycle(members: members.sorted { $0.rawValue < $1.rawValue })))
                    break
                }
                if settled.contains(current) { break }
                positionInPath[current] = path.count
                path.append(current)
                cursor = candidates[current]
            }
            settled.formUnion(path)
        }

        repair.parentBySession = candidates
        var children: [SessionID: [SessionID]] = [:]
        for child in orderedIDs {
            guard let parent = candidates[child] else { continue }
            children[parent, default: []].append(child)
        }
        repair.childrenBySession = children
        return repair
    }

    /// Worker lineage plus its root map. `orderedIDs` is already in sibling order, so the child
    /// lists inherit that order without a second sort.
    static func workerTree(
        sessions: [SessionSummary],
        orderedIDs: [SessionID],
        summaryByID: [SessionID: SessionSummary]
    ) -> (tree: HydrangeaProjectionTree, diagnostics: [HydrangeaProjectionDiagnostic]) {
        let repair = repairEdges(
            sessions: sessions,
            orderedIDs: orderedIDs,
            parentOf: { $0.workerParentSessionID },
            reportMissingParent: true)
        var diagnostics = repair.diagnostics

        var topmostCache: [SessionID: SessionID] = [:]
        func topmost(_ session: SessionID) -> SessionID {
            if let cached = topmostCache[session] { return cached }
            var chain: [SessionID] = []
            var cursor = session
            while let parent = repair.parentBySession[cursor] {
                chain.append(cursor)
                cursor = parent
                if let cached = topmostCache[cursor] {
                    cursor = cached
                    break
                }
            }
            for member in chain { topmostCache[member] = cursor }
            topmostCache[session] = cursor
            return cursor
        }

        func subtreeContains(_ root: SessionID, _ candidate: SessionID) -> Bool {
            var stack = repair.childrenBySession[root] ?? []
            var seen: Set<SessionID> = [root]
            while let next = stack.popLast() {
                if next == candidate { return true }
                guard seen.insert(next).inserted else { continue }
                stack.append(contentsOf: repair.childrenBySession[next] ?? [])
            }
            return false
        }

        // A top-level node keeps the root the owner advertised for it — that is what makes a
        // partial mirror still say which tree a stranded child belongs to — unless honoring it
        // would point *down* into the node's own subtree.
        var resolvedTopRoot: [SessionID: SessionID] = [:]
        var invertedRoot: Set<SessionID> = []
        func rootForTop(_ top: SessionID) -> SessionID {
            if let cached = resolvedTopRoot[top] { return cached }
            var result = top
            if let advertised = summaryByID[top]?.workerRootSessionID, advertised != top {
                if subtreeContains(top, advertised) {
                    invertedRoot.insert(top)
                    diagnostics.append(
                        HydrangeaProjectionDiagnostic(
                            session: top, kind: .rootBelowNode(advertised: advertised)))
                } else {
                    result = advertised
                }
            }
            resolvedTopRoot[top] = result
            return result
        }

        var rootBySession: [SessionID: SessionID] = [:]
        for session in orderedIDs {
            let root = rootForTop(topmost(session))
            rootBySession[session] = root
            // A node already reported for advertising a root below itself is not reported twice.
            guard !invertedRoot.contains(session) else { continue }
            if let advertised = summaryByID[session]?.workerRootSessionID, advertised != root {
                diagnostics.append(
                    HydrangeaProjectionDiagnostic(
                        session: session,
                        kind: .rootMismatch(advertised: advertised, derived: root)))
            }
        }

        let tree = HydrangeaProjectionTree(
            parentBySession: repair.parentBySession,
            childrenBySession: repair.childrenBySession,
            rootBySession: rootBySession)
        return (tree, diagnostics)
    }

    /// Dependency lineage. Built from its own field alone, with no root map and no reference to
    /// the worker edges — merging the two would make a worktree wait look like a spawned child.
    static func dependencyTree(
        sessions: [SessionSummary],
        orderedIDs: [SessionID]
    ) -> (tree: HydrangeaDependencyTree, diagnostics: [HydrangeaProjectionDiagnostic]) {
        let repair = repairEdges(
            sessions: sessions,
            orderedIDs: orderedIDs,
            parentOf: { $0.dependencyParentSessionID },
            reportMissingParent: false)
        let tree = HydrangeaDependencyTree(
            parentBySession: repair.parentBySession,
            childrenBySession: repair.childrenBySession)
        return (tree, repair.diagnostics)
    }
}
