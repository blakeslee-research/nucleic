import Foundation
import HydrangeaProtocol

/// The durable record of evacuation runs (docs/AGENT_EVACUATION.md R5, R14): each run, and each
/// row's outcome before and after its move. It is diagnostics and crash evidence, not a queue:
/// after a relaunch an unfinished run is marked `interrupted` and is never resumed, and a move
/// that was in flight is left to the transfer engine's own recovery.
public struct HydrangeaEvacuationLedgerDocument: Codable, Sendable, Equatable {
    public struct Row: Codable, Sendable, Equatable {
        public enum Phase: String, Codable, Sendable {
            /// Not started yet.
            case pending
            /// The move to `refuge` was started.
            case moving
            /// The row has its outcome.
            case settled
        }

        public var sessionID: SessionID
        public var phase: Phase
        /// The refuge of the move in flight, or of the move that landed.
        public var refuge: String?
        public var outcome: HydrangeaEvacuationOutcome?
        /// The process went away while this row's move was in flight. Whether it passed its
        /// tombstone is the transfer journal's to say; recovery finishes or restores it.
        public var interruptedInFlight: Bool

        public init(
            sessionID: SessionID, phase: Phase = .pending, refuge: String? = nil,
            outcome: HydrangeaEvacuationOutcome? = nil, interruptedInFlight: Bool = false
        ) {
            self.sessionID = sessionID
            self.phase = phase
            self.refuge = refuge
            self.outcome = outcome
            self.interruptedInFlight = interruptedInFlight
        }
    }

    public struct Entry: Codable, Sendable, Equatable {
        public enum State: String, Codable, Sendable {
            case running
            case finished
            case cancelled
            /// The process went away mid-run; found at the next start.
            case interrupted
        }

        public var id: HydrangeaEvacuationID
        public var request: HydrangeaEvacuationRequest
        public var state: State
        public var startedAt: Date
        public var finishedAt: Date?
        /// In the plan's order: the movable rows first, then the stranded ones.
        public var rows: [Row]

        public init(
            id: HydrangeaEvacuationID, request: HydrangeaEvacuationRequest, state: State,
            startedAt: Date, finishedAt: Date? = nil, rows: [Row]
        ) {
            self.id = id
            self.request = request
            self.state = state
            self.startedAt = startedAt
            self.finishedAt = finishedAt
            self.rows = rows
        }
    }

    /// Oldest first, at most `HydrangeaEvacuationLedger.retainedRuns`.
    public var runs: [Entry]

    public init(runs: [Entry] = []) { self.runs = runs }
}

/// Keeps the ledger document in step with a run. Pure, like `HydrangeaResuscitationLedger`: it
/// decides, and a `HydrangeaEvacuationLedgerStore` stores.
public enum HydrangeaEvacuationLedger {
    /// Runs kept for diagnostics.
    public static let retainedRuns = 20

    public static func begin(
        _ document: inout HydrangeaEvacuationLedgerDocument, run: HydrangeaEvacuationRun,
        plan: HydrangeaEvacuationPlan
    ) {
        let rows = plan.rows.map { row in
            row.stranded.map {
                HydrangeaEvacuationLedgerDocument.Row(
                    sessionID: row.sessionID, phase: .settled, outcome: .stranded($0))
            } ?? HydrangeaEvacuationLedgerDocument.Row(sessionID: row.sessionID)
        }
        document.runs.removeAll { $0.id == run.id }
        document.runs.append(.init(
            id: run.id, request: run.request, state: .running, startedAt: run.startedAt,
            rows: rows))
        if document.runs.count > retainedRuns {
            document.runs.removeFirst(document.runs.count - retainedRuns)
        }
    }

    public static func moving(
        _ document: inout HydrangeaEvacuationLedgerDocument, run id: HydrangeaEvacuationID,
        session: SessionID, refuge: String
    ) {
        update(&document, run: id, session: session) {
            $0.phase = .moving
            $0.refuge = refuge
        }
    }

    public static func settle(
        _ document: inout HydrangeaEvacuationLedgerDocument, run id: HydrangeaEvacuationID,
        session: SessionID, outcome: HydrangeaEvacuationOutcome
    ) {
        update(&document, run: id, session: session) {
            $0.phase = .settled
            $0.outcome = outcome
            switch outcome {
            case .moved(let refuge), .movedAckPending(let refuge): $0.refuge = refuge
            case .refused, .stranded, .cancelled: break
            }
        }
    }

    public static func finish(
        _ document: inout HydrangeaEvacuationLedgerDocument, run: HydrangeaEvacuationRun
    ) {
        guard let index = document.runs.firstIndex(where: { $0.id == run.id }) else { return }
        document.runs[index].state = run.cancelled ? .cancelled : .finished
        document.runs[index].finishedAt = run.finishedAt
    }

    /// At start-up: a run still marked running was cut off by the process going away. It is
    /// marked interrupted, and a row whose move was in flight is flagged rather than retried.
    /// Returns whether anything changed.
    @discardableResult
    public static func markInterrupted(_ document: inout HydrangeaEvacuationLedgerDocument) -> Bool {
        var changed = false
        for index in document.runs.indices where document.runs[index].state == .running {
            document.runs[index].state = .interrupted
            for row in document.runs[index].rows.indices
            where document.runs[index].rows[row].phase == .moving {
                document.runs[index].rows[row].interruptedInFlight = true
            }
            changed = true
        }
        return changed
    }

    private static func update(
        _ document: inout HydrangeaEvacuationLedgerDocument, run id: HydrangeaEvacuationID,
        session: SessionID, _ change: (inout HydrangeaEvacuationLedgerDocument.Row) -> Void
    ) {
        guard let run = document.runs.firstIndex(where: { $0.id == id }),
              let row = document.runs[run].rows.firstIndex(where: { $0.sessionID == session })
        else { return }
        change(&document.runs[run].rows[row])
    }
}

/// Where the ledger lives. The node keeps one under its durability store root; tests pass an
/// in-memory one. Moves on different refuges report at once, so a change is applied and stored
/// as one step rather than as a load and a save that another report could interleave.
public protocol HydrangeaEvacuationLedgerStore: Sendable {
    func load() async -> HydrangeaEvacuationLedgerDocument
    func update(_ change: @Sendable (inout HydrangeaEvacuationLedgerDocument) -> Void) async
}

/// `hydrangea/evacuation/ledger.json` below the durability store root, through the node's
/// versioned, read-back-verified document store. A failed write is not fatal to the run: the
/// ledger records a run, it does not drive one.
public actor FileHydrangeaEvacuationLedgerStore: HydrangeaEvacuationLedgerStore {
    private let store: FileHydrangeaDocumentStore<HydrangeaEvacuationLedgerDocument>
    private var cached: HydrangeaEvacuationLedgerDocument?

    public init(durabilityStoreRoot: URL) {
        store = FileHydrangeaDocumentStore(url: Self.url(durabilityStoreRoot: durabilityStoreRoot))
    }

    public static func url(durabilityStoreRoot: URL) -> URL {
        durabilityStoreRoot.appendingPathComponent("hydrangea/evacuation/ledger.json")
    }

    public func load() async -> HydrangeaEvacuationLedgerDocument {
        if let cached { return cached }
        let document = ((try? await store.read()) ?? nil) ?? HydrangeaEvacuationLedgerDocument()
        cached = cached ?? document
        return cached ?? document
    }

    public func update(
        _ change: @Sendable (inout HydrangeaEvacuationLedgerDocument) -> Void
    ) async {
        var document = await load()
        change(&document)
        cached = document
        try? await store.write(document)
    }
}

public actor InMemoryHydrangeaEvacuationLedgerStore: HydrangeaEvacuationLedgerStore {
    private var document: HydrangeaEvacuationLedgerDocument

    public init(_ document: HydrangeaEvacuationLedgerDocument = .init()) {
        self.document = document
    }

    public func load() async -> HydrangeaEvacuationLedgerDocument { document }

    public func update(
        _ change: @Sendable (inout HydrangeaEvacuationLedgerDocument) -> Void
    ) async {
        change(&document)
    }
}
