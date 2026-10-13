import Foundation
import HydrangeaProtocol

public struct TransferSourceEligibilityFacts: Codable, Sendable, Equatable {
    public let hasTurnInFlight: Bool
    public let nvrsionActive: Bool
    public let hasWorktree: Bool
    public let hasBranch: Bool
    public let hasBaseSHA: Bool
    public let isNested: Bool
    public let isParentOfLiveChild: Bool
    // The two step-handoff facts (B2) are stored as nil-or-true so the synthesized coding omits
    // them when false and a payload without them decodes as false.
    private let stepBoundariesFlag: Bool?
    private let stepHandoffFlag: Bool?

    private enum CodingKeys: String, CodingKey {
        case hasTurnInFlight, nvrsionActive, hasWorktree, hasBranch, hasBaseSHA
        case isNested, isParentOfLiveChild
        case stepBoundariesFlag = "supportsStepBoundaries", stepHandoffFlag = "stepHandoffRequested"
    }

    public init(
        hasTurnInFlight: Bool, nvrsionActive: Bool, hasWorktree: Bool,
        hasBranch: Bool, hasBaseSHA: Bool, isNested: Bool,
        isParentOfLiveChild: Bool, supportsStepBoundaries: Bool = false,
        stepHandoffRequested: Bool = false
    ) {
        self.hasTurnInFlight = hasTurnInFlight; self.nvrsionActive = nvrsionActive
        self.hasWorktree = hasWorktree; self.hasBranch = hasBranch
        self.hasBaseSHA = hasBaseSHA; self.isNested = isNested
        self.isParentOfLiveChild = isParentOfLiveChild
        self.stepBoundariesFlag = supportsStepBoundaries ? true : nil
        self.stepHandoffFlag = stepHandoffRequested ? true : nil
    }

    /// The session's backend can park its turn at a durable step boundary (A4,
    /// `supportsStepBoundaries`), so a mid-turn session can still move by step handoff (B2).
    public var supportsStepBoundaries: Bool { stepBoundariesFlag ?? false }
    /// The move was asked for as a step-boundary handoff (`TransferRequest.stepHandoff`).
    public var stepHandoffRequested: Bool { stepHandoffFlag ?? false }
    /// A mid-turn session may move only as a step handoff its backend can honor (B2).
    public var canHandOffAtStep: Bool { stepHandoffRequested && supportsStepBoundaries }
}

/// Pure DTO classifier. App-owned session/project/controller state is reduced to these facts by
/// the payload delegate before it crosses into the transfer engine.
public enum TransferClassifier {
    /// The session-level reject reason, or nil if the session itself is transferable. Does NOT
    /// probe the repo shape (shallow/LFS/…) — combine with `TransferGitProbe.repoShape`.
    ///
    public static func sourceReject(_ facts: TransferSourceEligibilityFacts) -> TransferRejectReason? {
        // A live backend process must quiesce first, unless the move is a step handoff its
        // backend can honor (B2): the source then pauses the turn at its next durable step once
        // the lease holds the session. A plain move of a mid-turn session still rejects.
        if facts.hasTurnInFlight && !facts.canHandOffAtStep { return .notQuiescent }
        // Shared-trunk (nvrsion) sessions have no per-session worktree/branch to bundle.
        if facts.nvrsionActive { return .nvrsion }
        // Nothing to move without a worktree + branch + base.
        guard facts.hasWorktree, facts.hasBranch, facts.hasBaseSHA else {
            return .noWorktree
        }
        // A nested child, or a parent of still-live children — its lineage can't move on its own.
        if facts.isNested || facts.isParentOfLiveChild { return .nestedOrParent }
        return nil
    }
}
