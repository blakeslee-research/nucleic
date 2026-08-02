import Foundation

/// Pure state transition behind the transcript's bottom-follow gate.
///
/// Scroll geometry changes for two very different reasons: the user moves the viewport, or
/// streaming/layout changes move the content around it. Only the first may change follow state —
/// in either direction. Content growth cannot pull a reader out of history, and hydration churn
/// shrinking the content cannot re-arm following behind their back.
/// Keeping this decision free of SwiftUI state makes the anti-jitter contract directly testable.
enum TranscriptScrollFollowPolicy {
    /// Close enough to resume (or confirm) bottom following.
    static let followThreshold: CGFloat = 24
    /// Far enough that an active user scroll deliberately leaves the live tail.
    static let unfollowThreshold: CGFloat = 64

    /// Coarsens continuously-changing scroll geometry into the only three regions that can
    /// affect follow state. `onScrollGeometryChange` calls its action only when this Equatable
    /// value changes, so a thousand-point swipe costs two threshold callbacks rather than a
    /// main-actor callback for every rounded pixel.
    enum Region: Equatable {
        case atBottom
        case hysteresis
        case away
    }

    static func region(distanceToBottom: CGFloat) -> Region {
        if distanceToBottom <= followThreshold { return .atBottom }
        if distanceToBottom > unfollowThreshold { return .away }
        return .hysteresis
    }

    static func following(
        current: Bool,
        distanceToBottom: CGFloat,
        isSettling: Bool,
        isUserScrolling: Bool,
        isJumpingToBottom: Bool
    ) -> Bool {
        following(
            current: current,
            region: region(distanceToBottom: distanceToBottom),
            isSettling: isSettling,
            isUserScrolling: isUserScrolling,
            isJumpingToBottom: isJumpingToBottom)
    }

    static func following(
        current: Bool,
        region: Region,
        isSettling: Bool,
        isUserScrolling: Bool,
        isJumpingToBottom: Bool
    ) -> Bool {
        if region == .atBottom {
            // Re-engagement must be as deliberate as disengagement. Reaching the bottom
            // region used to re-engage unconditionally — safe for the eager path, where
            // programmatic changes only ever grow content below the viewport and so only
            // increase the distance to the bottom. The virtualized path broke that
            // assumption: chunk hydration collapses over-estimated placeholders, the
            // content shrinks under a reader parked in history, and the measured distance
            // can dip through the follow threshold with no user input at all. Following
            // then silently flipped on, and the next streamed delta yanked them to the
            // end. Require the arrival to be user-driven (a live scroll gesture or its
            // momentum) or an explicit jump; layout churn alone changes nothing.
            return current || isUserScrolling || isJumpingToBottom
        }
        if !isSettling,
           region == .away,
           isUserScrolling,
           !isJumpingToBottom {
            return false
        }
        return current
    }
}
