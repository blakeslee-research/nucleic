import Foundation

/// Why a session is moving, carried on the transfer so the refuge knows the move is part of an
/// evacuation (docs/AGENT_EVACUATION.md R7; hydrangea/docs/HYDRANGEA_EVACUATION_B1_PLAN.md §3).
///
/// It rides on `TransferOffer.evacuation` (and on the source's request), and is encoded only when
/// present, so an ordinary transfer is byte-identical to its pre-evacuation encoding. An old
/// destination ignores the key and imports an ordinary transfer.
///
/// `interruptedTurn` and `continuation` are R7's two fields. They ship now so that the step-boundary
/// handoff needs no second wire change; a quiescent move always sends both as `false`.
public struct HydrangeaEvacuationContext: Sendable, Codable, Equatable {
    public let evacuationID: HydrangeaEvacuationID
    /// Raw-string-backed, so a reason from a newer build decodes as itself.
    public let reason: HydrangeaDepartureReason
    /// The departing host's display name, for the transcript marker ("Interrupted to evacuate from …").
    public let sourceHostName: String
    /// The session was mid-turn when it was brought to a boundary.
    public let interruptedTurn: Bool
    /// The destination should send the automatic continuation prompt on arrival.
    public let continuation: Bool

    public init(
        evacuationID: HydrangeaEvacuationID, reason: HydrangeaDepartureReason,
        sourceHostName: String, interruptedTurn: Bool = false, continuation: Bool = false
    ) {
        self.evacuationID = evacuationID
        self.reason = reason
        self.sourceHostName = sourceHostName
        self.interruptedTurn = interruptedTurn
        self.continuation = continuation
    }

    private enum CodingKeys: String, CodingKey {
        case evacuationID, reason, sourceHostName, interruptedTurn, continuation
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        evacuationID = try c.decode(HydrangeaEvacuationID.self, forKey: .evacuationID)
        reason = try c.decode(HydrangeaDepartureReason.self, forKey: .reason)
        sourceHostName = try c.decode(String.self, forKey: .sourceHostName)
        interruptedTurn = (try? c.decodeIfPresent(Bool.self, forKey: .interruptedTurn)) ?? false
        continuation = (try? c.decodeIfPresent(Bool.self, forKey: .continuation)) ?? false
    }
}
