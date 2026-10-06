import Foundation

/// The session owner-generation fence stamp (docs/AGENT_RESUSCITATION.md §4): which device owns a
/// session, and at what generation. It is the only guard that keeps a resuscitated session and
/// its returning original from both writing.
///
/// This is deliberately not consensus. The generation only advances, and every host defers to the
/// highest stamp it has seen, so a late writer learns it was superseded and steps down.
public struct SessionOwnership: Sendable, Codable, Equatable, Hashable {
    /// A session's first generation. It is 1, not 0, because every shard head written before the
    /// fence existed carries the placeholder generation 1, and a lower generation never advances a
    /// head (HYDRANGEA_SHARDING §10).
    public static let baselineGeneration: UInt64 = 1

    public let ownerDeviceID: String
    public let generation: UInt64

    public init(ownerDeviceID: String, generation: UInt64) {
        self.ownerDeviceID = ownerDeviceID
        self.generation = generation
    }

    /// A newly created session's stamp.
    public static func baseline(ownerDeviceID: String) -> SessionOwnership {
        SessionOwnership(ownerDeviceID: ownerDeviceID, generation: baselineGeneration)
    }

    /// The stamp `deviceID` writes to take the session over from `current`: one generation higher.
    public static func claim(by deviceID: String, over current: SessionOwnership) -> SessionOwnership {
        SessionOwnership(ownerDeviceID: deviceID, generation: current.generation + 1)
    }

    /// Whether this stamp wins over `other`. A higher generation wins. At equal generations, two
    /// hosts claimed at once, and the lexicographically lower device ID wins (§4.2), so every host
    /// reaches the same answer without exchanging messages. A stamp never outranks itself.
    public func outranks(_ other: SessionOwnership) -> Bool {
        if generation != other.generation { return generation > other.generation }
        return ownerDeviceID < other.ownerDeviceID
    }
}
