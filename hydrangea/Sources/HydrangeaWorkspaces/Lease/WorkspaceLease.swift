import Foundation
import HydrangeaProtocol

/// A local hold on a workspace: today's busy ref-count made explicit (C1 plan §1.6). `Codable` and
/// carrying the owner's fence generation so C5's cross-host lease can wrap one without reshaping it:
/// a remote lease is a local lease on the serving host plus a wire handle.
public struct WorkspaceLease: Sendable, Hashable, Codable {
    /// Why the lease is held. Both kinds count the same way against idle stop and suspend.
    public enum Kind: String, Sendable, Hashable, Codable {
        /// A turn (or a tool call) is running in the workspace.
        case run
        /// A background wait (a monitor) keeps the workspace alive between turns.
        case pin
    }

    public let id: UUID
    public let workspace: WorkspaceID
    /// The name the engine runs the workspace under; randomized for shared control containers, so
    /// an agent cannot recognize or target a sibling sandbox.
    public let physicalName: String
    /// The engine's generation for the workspace; a restart bumps it, which invalidates the lease.
    public let generation: UInt64
    public let owner: SessionID
    /// The session fence generation (C5 carries it across hosts); `nil` for a host-local owner.
    public let ownerGeneration: UInt64?
    public let kind: Kind
    public let acquiredAt: Date

    public init(
        id: UUID = UUID(), workspace: WorkspaceID, physicalName: String, generation: UInt64,
        owner: SessionID, ownerGeneration: UInt64?, kind: Kind = .run, acquiredAt: Date
    ) {
        self.id = id
        self.workspace = workspace
        self.physicalName = physicalName
        self.generation = generation
        self.owner = owner
        self.ownerGeneration = ownerGeneration
        self.kind = kind
        self.acquiredAt = acquiredAt
    }

    /// Whether this lease still refers to the workspace instance an engine reports at `generation`.
    public func isCurrent(atGeneration generation: UInt64) -> Bool { self.generation == generation }

    /// Whether `other` fences this lease out: the same owner at a strictly newer fence generation
    /// (a takeover elsewhere). Leases without a fence generation are never fenced.
    public func isFenced(by other: WorkspaceLease) -> Bool {
        guard other.owner == owner, let mine = ownerGeneration, let theirs = other.ownerGeneration
        else { return false }
        return theirs > mine
    }
}

/// Acquiring and releasing local leases. Implemented by the portable managers (W5, D4) and, in C5,
/// wrapped by the cross-host `EnvironmentLease`.
public protocol WorkspaceLeasing: Sendable {
    /// Bring the workspace up if needed and hold it for `owner`.
    func acquire(
        _ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?,
        kind: WorkspaceLease.Kind
    ) async throws -> WorkspaceLease
    /// Drop a hold. Releasing the last hold starts the class's idle timer. Idempotent.
    func release(_ lease: WorkspaceLease) async
    /// Register a live run so losing the workspace calls `onLost`. `nil` when the lease is stale.
    func attach(_ lease: WorkspaceLease, onLost: @escaping @Sendable () async -> Void) async
        -> WorkspaceRunAttachment?
}

extension WorkspaceLeasing {
    /// A run lease (the common case).
    public func acquire(_ spec: WorkspaceSpec, for owner: SessionID, ownerGeneration: UInt64?)
        async throws -> WorkspaceLease
    {
        try await acquire(spec, for: owner, ownerGeneration: ownerGeneration, kind: .run)
    }
}
