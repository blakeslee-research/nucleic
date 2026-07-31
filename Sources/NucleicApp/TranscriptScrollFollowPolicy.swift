import Foundation

/// Pure state transition behind the transcript's bottom-follow gate.
///
/// Scroll geometry changes for two very different reasons: the user moves the viewport, or
/// streaming/layout changes move the content around it. Only the first may disengage following.
/// Keeping this decision free of SwiftUI state makes the anti-jitter contract directly testable.
enum TranscriptScrollFollowPolicy {
    /// Close enough to resume (or confirm) bottom following.
    static let followThreshold: CGFloat = 24
    /// Far enough that an active user scroll deliberately leaves the live tail.
    static let unfollowThreshold: CGFloat = 64

    static func following(
        current: Bool,
        distanceToBottom: CGFloat,
        isSettling: Bool,
        isUserScrolling: Bool,
        isJumpingToBottom: Bool
    ) -> Bool {
        if distanceToBottom <= followThreshold { return true }
        if !isSettling,
           distanceToBottom > unfollowThreshold,
           isUserScrolling,
           !isJumpingToBottom {
            return false
        }
        return current
    }
}
