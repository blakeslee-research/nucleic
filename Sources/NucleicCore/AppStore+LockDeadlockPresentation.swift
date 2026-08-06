import Foundation

extension AppStore {
    /// Whether `sessionID` should show the in-chat file-lock deadlock alert.
    ///
    /// `deadlockedSessions` is the lock manager's authoritative snapshot, refreshed by the
    /// reconciliation loop. `lockWaits`, however, is published synchronously for each blocked
    /// chat before its suspending acquire begins. Deriving the same wait-for cycle from those
    /// presentation records closes the interval where the enqueue that completed a cycle has not
    /// yet driven reconciliation: every chat in the cycle changes from "Waiting" to "Deadlocked"
    /// together instead of whichever chat happened to be covered by the last manager snapshot.
    public func isSessionInFileLockDeadlock(_ sessionID: SessionID) -> Bool {
        deadlockedSessions.contains(sessionID)
            || Self.fileLockWaitCycleSessions(lockWaits).contains(sessionID)
    }

    /// Every node lying on a directed cycle in the presentation wait-for graph. A chat waiting on
    /// a deadlocked participant but not itself reachable from that participant is intentionally
    /// excluded: it is blocked by the cycle, not part of the cycle.
    static func fileLockWaitCycleSessions(
        _ waits: [SessionID: LockWaitInfo]
    ) -> Set<SessionID> {
        let edges = waits.mapValues { Set($0.holders.map(\.sessionID)) }
        var onCycle = Set<SessionID>()
        for start in edges.keys {
            var stack = Array(edges[start] ?? [])
            var visited = Set<SessionID>()
            while let node = stack.popLast() {
                if node == start {
                    onCycle.insert(start)
                    break
                }
                guard visited.insert(node).inserted else { continue }
                stack.append(contentsOf: edges[node] ?? [])
            }
        }
        return onCycle
    }
}
