import Foundation
import HydrangeaProtocol

/// The two app-side rules the shipped item-2 Resuscitate left open (docs/AGENT_RESUSCITATION.md
/// §10 item 2): which sessions a Mac advertises as rescuable (decision 5's per-project opt-out),
/// and how an arrival by resuscitation reads next to an arrival by transfer. Pure, so the rules
/// are tested without an `AppStore`.
public enum ResuscitationPolicy {
    /// The ownership stamp this Mac publishes for one of its sessions, or nil when it must not be
    /// advertised. The stamp is the existing marker that makes a session a resuscitation
    /// candidate on a peer (decision 2): a summary without it never enters a peer's ledger, and a
    /// connected peer drops a candidate whose summary loses it. So omitting it is the opt-out,
    /// with no new wire field.
    ///
    /// Nil also when the session was moved away, or this Mac does not yet know its own device ID
    /// (a stamp can't be judged without one). The opt-out is per host: it governs what *this* Mac
    /// publishes, so a peer's own setting never changes what this Mac advertises.
    public static func publishedOwnership(
        sessionMovedAway: Bool, localDeviceID: String?, generation: UInt64?, projectOptedOut: Bool
    ) -> SessionOwnership? {
        guard !sessionMovedAway, !projectOptedOut, let localDeviceID else { return nil }
        return SessionOwnership(
            ownerDeviceID: localDeviceID,
            generation: generation ?? SessionOwnership.baselineGeneration)
    }
}

/// How a session that arrived from another Mac is described. A transfer says "Arrived from
/// <Mac>"; a resuscitation, where the source was gone, says "Resuscitated from <Mac>". The
/// pairing mirrors the source's "Moved to <Mac>".
public enum ResuscitationProvenance {
    /// The transfer ID the resuscitator gives its arrivals, `resuscitate-<sessionID>`
    /// (`HydrangeaSessionResuscitator.resuscitate`). A transfer's ID never starts with it.
    public static let transferIDPrefix = "resuscitate-"

    /// Rides `FeedEvent.detail` of a `transferredIn` event for a resuscitation. The kind stays
    /// `transferredIn` so every build still renders the row; only this build words it differently.
    public static let feedDetail = "resuscitated"

    public static func isResuscitation(transferID: String) -> Bool {
        transferID.hasPrefix(transferIDPrefix)
    }

    /// "Resuscitated from <host>" or "Arrived from <host>".
    public static func arrivalLabel(from host: String, byResuscitation: Bool) -> String {
        "\(byResuscitation ? "Resuscitated from" : "Arrived from") \(host)"
    }

    /// The activity-feed headline for a `transferredIn` event.
    public static func feedHeadline(counterpartHostName: String?, detail: String?) -> String {
        arrivalLabel(
            from: counterpartHostName ?? "another Mac", byResuscitation: detail == feedDetail)
    }
}
