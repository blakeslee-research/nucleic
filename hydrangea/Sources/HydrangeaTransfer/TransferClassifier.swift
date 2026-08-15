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

    private enum CodingKeys: String, CodingKey {
        case hasTurnInFlight, nvrsionActive, hasWorktree, hasBranch, hasBaseSHA
        case isNested, isParentOfLiveChild
    }

    public init(
        hasTurnInFlight: Bool, nvrsionActive: Bool, hasWorktree: Bool,
        hasBranch: Bool, hasBaseSHA: Bool, isNested: Bool,
        isParentOfLiveChild: Bool
    ) {
        self.hasTurnInFlight = hasTurnInFlight; self.nvrsionActive = nvrsionActive
        self.hasWorktree = hasWorktree; self.hasBranch = hasBranch
        self.hasBaseSHA = hasBaseSHA; self.isNested = isNested
        self.isParentOfLiveChild = isParentOfLiveChild
    }
}

/// Pure DTO classifier. App-owned session/project/controller state is reduced to these facts by
/// the payload delegate before it crosses into the transfer engine.
public enum TransferClassifier {
    /// The session-level reject reason, or nil if the session itself is transferable. Does NOT
    /// probe the repo shape (shallow/LFS/…) — combine with `TransferGitProbe.repoShape`.
    ///
    public static func sourceReject(_ facts: TransferSourceEligibilityFacts) -> TransferRejectReason? {
        // A live backend process must quiesce first.
        if facts.hasTurnInFlight { return .notQuiescent }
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
