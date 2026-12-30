import Foundation
import HydrangeaProtocol
import Observation

// MARK: - The Home page's "what are my agents doing" area
//
// Two halves, kept apart on purpose:
//
// - **Who is in flight, and in what state**, is a pure function of the sidebar's published
//   snapshot (`AppStore.sidebarPresentation`). That snapshot already folds peer Macs' and cloud
//   runners' chats under their projects, hides Orchestra workers while projecting their attention
//   onto the supervisor's row, and is assigned only when something a row draws changed — so the
//   Home area inherits all of that, and a streaming turn that only appends prose leaves it alone.
//
// - **What each local chat is doing right now** ("Running swift build") is `ChatActivityBoard`: a
//   small observable of its own, so the per-tool-call writes it takes wake the handful of Home rows
//   that read it and nothing else in the app.

/// Where an in-flight chat sits on the Home status area, in the order the area lists them: what
/// needs the user first, then live work, then work that is waiting to start or watching in the
/// background.
public enum HomeAgentState: Int, Sendable, Comparable, CaseIterable {
    /// Blocked on the user — an approval, a question, a reply it asked for, a stalled autoship,
    /// or one of its Orchestra workers waiting on any of those.
    case needsYou
    /// Mid-turn: provisioning its worktree or running.
    case running
    /// Turn over, but waiting on an armed background watch (`nucleic_monitor`) — not done, and
    /// not waiting on the user.
    case monitoring
    /// Prepared, parked on a host-side concurrency slot before its turn starts.
    case queued

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// The state a chat's row reads as, or `nil` when it isn't in flight — idle, done, finished,
    /// interrupted or errored chats drop off the Home area.
    ///
    /// `needsAttention` is the sidebar row's own predicate (`SessionSummary.needsAttention`,
    /// projected-row first), so the Home area and the sidebar's attention pulse can never disagree
    /// about which chat is waiting on you.
    public static func classify(
        status: SessionStatus, disposition: TurnDisposition?, needsAttention: Bool
    ) -> HomeAgentState? {
        if needsAttention { return .needsYou }
        switch status {
        // `.awaitingApproval` without `needsAttention` shouldn't happen (the predicate covers it),
        // but if a projected row ever says so it is still a turn in flight, not a finished chat.
        case .running, .provisioning, .awaitingApproval: return .running
        case .queued: return .queued
        case .awaitingInput where disposition == .waitingBackground: return .monitoring
        case .idle, .awaitingInput, .finished, .interrupted, .error: return nil
        }
    }
}

/// One chat on the Home status area: the sidebar's row for it, and the state it reads as.
public struct HomeAgentEntry: Sendable, Equatable, Identifiable {
    public let row: SidebarSessionPresentation
    public let state: HomeAgentState
    public var id: String { row.rowID }

    public init(row: SidebarSessionPresentation, state: HomeAgentState) {
        self.row = row
        self.state = state
    }
}

/// Every in-flight chat across the mesh, grouped by `HomeAgentState` and otherwise in the
/// sidebar's own order (favorites, then most recent user message) so the Home area and the
/// sidebar list the same chats the same way.
public struct HomeAgentStatus: Sendable, Equatable {
    public let entries: [HomeAgentEntry]

    public static let empty = HomeAgentStatus(entries: [])

    public init(entries: [HomeAgentEntry]) {
        self.entries = entries
    }

    /// Derive from the sidebar's sections. Only the active pools are read — an archived chat is
    /// out of the user's way by choice — and a row that appears under two sections (it shouldn't,
    /// but the pools are the store's naming state, not this type's) is listed once.
    public init(sections: [SidebarProjectSection]) {
        var seen = Set<String>()
        var entries: [HomeAgentEntry] = []
        for section in sections {
            for row in section.active where row.movedTo == nil && seen.insert(row.rowID).inserted {
                guard let state = HomeAgentState.classify(
                    status: row.status, disposition: row.disposition,
                    needsAttention: row.needsAttention)
                else { continue }
                entries.append(HomeAgentEntry(row: row, state: state))
            }
        }
        // Stable: within a state the sidebar's order is kept.
        self.entries = entries.enumerated()
            .sorted { ($0.element.state, $0.offset) < ($1.element.state, $1.offset) }
            .map(\.element)
    }

    public var isEmpty: Bool { entries.isEmpty }

    /// How many chats are in `state`.
    public func count(_ state: HomeAgentState) -> Int {
        entries.reduce(0) { $0 + ($1.state == state ? 1 : 0) }
    }
}

/// What each local, user-started chat is doing right now, and how many Orchestra workers under
/// each supervisor are mid-turn — the live half of the Home status area.
///
/// Its own `@Observable` (held by `AppStore` as a `let`, so reaching it observes nothing on the
/// store) because it is written whenever a chat enters a new tool call or phase. On the store, those
/// writes would invalidate every view that reads the store's activity map; here they reach only
/// the Home rows that ask. `SessionActivity.advanced` returns an unchanged reading as-is, so a
/// streaming chunk that says nothing new writes nothing at all.
@MainActor
@Observable
public final class ChatActivityBoard {
    /// Live readings for local top-level chats, keyed by session. Nil (absent) between turns.
    public private(set) var activities: [SessionID: SessionActivity] = [:]
    /// Per supervisor (spawn-tree root), how many of its local workers are mid-turn.
    public private(set) var activeWorkerCounts: [SessionID: Int] = [:]
    /// Which root each currently-active worker was counted under, so it is uncounted from the same
    /// root when its turn ends or it is torn down.
    @ObservationIgnored private var activeWorkerRoots: [SessionID: SessionID] = [:]

    public init() {}

    public func activity(for sessionID: SessionID) -> SessionActivity? {
        activities[sessionID]
    }

    public func activeWorkers(under root: SessionID) -> Int {
        activeWorkerCounts[root] ?? 0
    }

    /// Fold an ingested batch into a top-level chat's reading.
    func fold(_ batch: [AgentEvent], for sessionID: SessionID, relativeTo root: String?) {
        let current = activities[sessionID]
        let next = SessionActivity.advanced(from: current, by: batch, relativeTo: root)
        if next != current { activities[sessionID] = next }
    }

    /// Record whether a worker is mid-turn, under its spawn-tree root.
    func noteWorker(_ sessionID: SessionID, root: SessionID, active: Bool) {
        let counted = activeWorkerRoots[sessionID]
        if active {
            guard counted == nil else { return }
            activeWorkerRoots[sessionID] = root
            activeWorkerCounts[root, default: 0] += 1
        } else if let counted {
            uncount(sessionID, from: counted)
        }
    }

    /// Drop everything known about a session that is gone.
    func forget(_ sessionID: SessionID) {
        if activities[sessionID] != nil { activities[sessionID] = nil }
        if let counted = activeWorkerRoots[sessionID] { uncount(sessionID, from: counted) }
    }

    private func uncount(_ sessionID: SessionID, from root: SessionID) {
        activeWorkerRoots[sessionID] = nil
        let remaining = (activeWorkerCounts[root] ?? 1) - 1
        activeWorkerCounts[root] = remaining > 0 ? remaining : nil
    }
}
