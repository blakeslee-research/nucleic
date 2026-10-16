import Foundation

/// One session a host stands by for (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §5.1),
/// published in `RunnerPresence.standbyCoverage`.
///
/// It means "this host holds a complete transcript mirror and a checkpoint slot for this session,
/// following this owner at this generation". It is membership, not freshness: an entry stays
/// while the stream behind it is detached, because the owner dying is exactly when every stream
/// detaches and the election must still count the standby. It goes only when the standby is
/// unassigned, the owner generation moves on, or the session is gone.
///
/// Until the lane wire (B5 W1) lands, an entry covers the mirror and checkpoints only: it says
/// nothing about a live lane, and no peer may read lane capability into it.
public struct HydrangeaStandbyCoverage: Codable, Sendable, Hashable, Comparable {
    public let sessionID: SessionID
    public let ownerDeviceID: String
    public let ownerGeneration: UInt64

    /// The overlay's bound: a card never carries more entries than this.
    public static let maxEntries = 256

    public init(sessionID: SessionID, ownerDeviceID: String, ownerGeneration: UInt64) {
        self.sessionID = sessionID
        self.ownerDeviceID = ownerDeviceID
        self.ownerGeneration = ownerGeneration
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.sessionID.rawValue != rhs.sessionID.rawValue {
            return lhs.sessionID.rawValue < rhs.sessionID.rawValue
        }
        if lhs.ownerDeviceID != rhs.ownerDeviceID { return lhs.ownerDeviceID < rhs.ownerDeviceID }
        return lhs.ownerGeneration < rhs.ownerGeneration
    }

    /// Sorted by session ID, one entry per session (the first after sorting wins), capped at
    /// ``maxEntries``. Every card is normalized this way on both encode and decode, so two hosts
    /// with the same coverage encode it identically.
    public static func normalized(_ entries: [HydrangeaStandbyCoverage]) -> [HydrangeaStandbyCoverage] {
        var seen = Set<SessionID>()
        var result: [HydrangeaStandbyCoverage] = []
        for entry in entries.sorted() where !entry.ownerDeviceID.isEmpty {
            guard seen.insert(entry.sessionID).inserted else { continue }
            result.append(entry)
            if result.count == maxEntries { break }
        }
        return result
    }
}

/// Decodes a coverage list leniently: a malformed entry is dropped alone, never the card.
struct HydrangeaLenientStandbyCoverageList: Decodable {
    let entries: [HydrangeaStandbyCoverage]

    private struct Entry: Decodable {
        let value: HydrangeaStandbyCoverage?
        init(from decoder: any Decoder) throws {
            value = try? HydrangeaStandbyCoverage(from: decoder)
        }
    }

    init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var entries: [HydrangeaStandbyCoverage] = []
        while !container.isAtEnd {
            if let entry = try container.decode(Entry.self).value { entries.append(entry) }
        }
        self.entries = HydrangeaStandbyCoverage.normalized(entries)
    }
}
