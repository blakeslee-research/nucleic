import Foundation
import HydrangeaProtocol

/// A background-wait hold (C1 plan §1.6, the `.pin` lease kind): while an owner only *waits* to be
/// re-invoked (a monitor armed, its turn ended), its workspaces on one host are not idle-stopped,
/// suspended or reaped. A run lease names one workspace; a pin names the owner and covers every
/// workspace it has on the host (its session container, its scratch boxes, its VM guests), and it
/// never boots one that is not running.
///
/// It carries the same owner fields as ``WorkspaceLease`` (`owner`, `ownerGeneration`, ``kind``
/// `.pin`), and is `Codable`, so C5's borrower can hold a grantor's pin by ``id`` exactly as it holds
/// a run lease (`release{leaseID}` when the pin drops). Pins are per owner: pinning twice and
/// releasing once leaves the owner unpinned, as the managers' background-wait marks always behaved.
public struct WorkspacePinLease: Sendable, Hashable, Codable {
    public let id: UUID
    public let owner: SessionID
    /// The session fence generation (C5 carries it across hosts); `nil` for a host-local owner.
    public let ownerGeneration: UInt64?
    public let acquiredAt: Date

    /// Always ``WorkspaceLease/Kind/pin``.
    public var kind: WorkspaceLease.Kind { .pin }

    public init(id: UUID = UUID(), owner: SessionID, ownerGeneration: UInt64?, acquiredAt: Date) {
        self.id = id
        self.owner = owner
        self.ownerGeneration = ownerGeneration
        self.acquiredAt = acquiredAt
    }

    /// Whether `other` fences this pin out: the same owner at a strictly newer fence generation (a
    /// takeover elsewhere), the rule ``WorkspaceLease/isFenced(by:)`` applies to run leases.
    public func isFenced(by other: WorkspacePinLease) -> Bool {
        guard other.owner == owner, let mine = ownerGeneration, let theirs = other.ownerGeneration
        else { return false }
        return theirs > mine
    }
}
