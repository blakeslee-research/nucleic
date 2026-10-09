import Foundation
import HydrangeaProtocol

public struct NucleicProjectionSessionKey: Hashable, Sendable, Codable {
    public let hostID: String
    public let sessionID: SessionID

    public init(hostID: String, sessionID: SessionID) {
        self.hostID = hostID
        self.sessionID = sessionID
    }
}

public struct NucleicProjectionProjectKey: Hashable, Sendable, Codable {
    public let hostID: String
    public let projectID: ProjectID

    public init(hostID: String, projectID: ProjectID) {
        self.hostID = hostID
        self.projectID = projectID
    }
}

public struct NucleicViewerSessionOverlay: Sendable, Equatable {
    public let unseenCompletion: Bool
    public let completionAcknowledgedAt: Date?
    public let keywords: [String]
    public let answeredApprovalIDs: Set<ApprovalID>

    public init(
        unseenCompletion: Bool = false,
        completionAcknowledgedAt: Date? = nil,
        keywords: [String] = [],
        answeredApprovalIDs: Set<ApprovalID> = []
    ) {
        self.unseenCompletion = unseenCompletion
        self.completionAcknowledgedAt = completionAcknowledgedAt
        self.keywords = keywords
        self.answeredApprovalIDs = answeredApprovalIDs
    }
}

/// Convenient singular name for callers that do not distinguish the session scope in prose.
public typealias NucleicViewerOverlay = NucleicViewerSessionOverlay

public struct NucleicViewerOverlays: Sendable, Equatable {
    public let sessions: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay]

    public init(sessions: [NucleicProjectionSessionKey: NucleicViewerSessionOverlay] = [:]) {
        self.sessions = sessions
    }
}

/// A small value-semantic owner for viewer-local state. The later fold consumes `snapshot`.
public struct NucleicViewerOverlayStore: Sendable, Equatable {
    public private(set) var snapshot: NucleicViewerOverlays

    /// Bumped by every mutation, so a consumer that derives something from `snapshot` can tell
    /// whether its derivation is still current without walking the table to find out.
    public private(set) var generation: UInt64 = 0

    public init(snapshot: NucleicViewerOverlays = NucleicViewerOverlays()) {
        self.snapshot = snapshot
    }

    public subscript(key: NucleicProjectionSessionKey) -> NucleicViewerSessionOverlay? {
        snapshot.sessions[key]
    }

    public mutating func set(
        _ overlay: NucleicViewerSessionOverlay,
        for key: NucleicProjectionSessionKey
    ) {
        var sessions = snapshot.sessions
        sessions[key] = overlay
        snapshot = NucleicViewerOverlays(sessions: sessions)
        generation &+= 1
    }

    public mutating func remove(for key: NucleicProjectionSessionKey) {
        var sessions = snapshot.sessions
        sessions.removeValue(forKey: key)
        snapshot = NucleicViewerOverlays(sessions: sessions)
        generation &+= 1
    }

    public mutating func removeAll() {
        snapshot = NucleicViewerOverlays()
        generation &+= 1
    }

    /// Contents only: `generation` is mutation bookkeeping, not part of the value's identity, so
    /// two stores holding the same overlays are equal however they each got there.
    public static func == (lhs: NucleicViewerOverlayStore, rhs: NucleicViewerOverlayStore) -> Bool {
        lhs.snapshot == rhs.snapshot
    }
}
