import Foundation

/// A named requirement lets lifecycle code ask for the complete prerequisite set without
/// duplicating source lists at every entry point.
public struct HydrangeaPersistenceRequirement: Sendable, Equatable {
    public let sources: Set<HydrangeaPersistenceSourceID>

    public init(sources: Set<HydrangeaPersistenceSourceID>) {
        self.sources = sources
    }

    public static let serverPrerequisites = HydrangeaPersistenceRequirement(
        sources: Set(HydrangeaPersistenceSourceID.allCases))

    /// Explicitly temporary at the coordinated Stage-7.3 boundary.
    public static let stage73UnusedSources: Set<HydrangeaPersistenceSourceID> = [
        .sessionAttribution,
        .sessionMirror,
        .settings,
        .credentialTombstones,
        .pairedDevices,
        .hostIdentity,
        .relayCredential,
    ]

    /// Retained as a source-compatible boundary name. Stage 7.5 activates the final four rows,
    /// so no source may remain unused after constructing the complete persistence runtime.
    public static let stage74UnusedSources: Set<HydrangeaPersistenceSourceID> = []
}

/// One coordinator-owned state machine. The value itself is not synchronized; the coordinator
/// keeps every transition actor-isolated.
struct HydrangeaStartupGate: Sendable {
    let source: HydrangeaPersistenceSourceID
    var state: HydrangeaPersistenceGateState
    var failure: HydrangeaPersistenceFailure?
    var changedAt: Date

    init(
        source: HydrangeaPersistenceSourceID,
        state: HydrangeaPersistenceGateState = .blocked,
        changedAt: Date
    ) {
        self.source = source
        self.state = state
        self.changedAt = changedAt
    }

    mutating func transition(
        to state: HydrangeaPersistenceGateState,
        failure: HydrangeaPersistenceFailure? = nil,
        at date: Date
    ) {
        self.state = state
        self.failure = failure
        self.changedAt = date
    }

    var snapshot: HydrangeaPersistenceGateSnapshot {
        HydrangeaPersistenceGateSnapshot(
            source: source, state: state, failure: failure, changedAt: changedAt)
    }
}
