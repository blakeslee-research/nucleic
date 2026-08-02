import Testing

@testable import NucleicApp

@Suite("Transcript scroll following")
struct TranscriptScrollFollowPolicyTests {
    @Test func continuousGeometryCollapsesIntoThreeThresholdRegions() {
        #expect(TranscriptScrollFollowPolicy.region(distanceToBottom: -20) == .atBottom)
        #expect(TranscriptScrollFollowPolicy.region(distanceToBottom: 24) == .atBottom)
        #expect(TranscriptScrollFollowPolicy.region(distanceToBottom: 25) == .hysteresis)
        #expect(TranscriptScrollFollowPolicy.region(distanceToBottom: 64) == .hysteresis)
        #expect(TranscriptScrollFollowPolicy.region(distanceToBottom: 65) == .away)
        #expect(TranscriptScrollFollowPolicy.region(distanceToBottom: 10_000) == .away)
    }

    @Test func streamedContentGrowthCannotDisengageFollowing() {
        #expect(TranscriptScrollFollowPolicy.following(
            current: true,
            distanceToBottom: 240,
            isSettling: false,
            isUserScrolling: false,
            isJumpingToBottom: false))
    }

    @Test func deliberateScrollPastHysteresisDisengagesFollowing() {
        #expect(!TranscriptScrollFollowPolicy.following(
            current: true,
            distanceToBottom: 65,
            isSettling: false,
            isUserScrolling: true,
            isJumpingToBottom: false))
    }

    @Test func hysteresisBandRetainsCurrentState() {
        #expect(TranscriptScrollFollowPolicy.following(
            current: true,
            distanceToBottom: 40,
            isSettling: false,
            isUserScrolling: true,
            isJumpingToBottom: false))
        #expect(!TranscriptScrollFollowPolicy.following(
            current: false,
            distanceToBottom: 40,
            isSettling: false,
            isUserScrolling: true,
            isJumpingToBottom: false))
    }

    @Test func userScrollReachingBottomReengagesFollowing() {
        #expect(TranscriptScrollFollowPolicy.following(
            current: false,
            distanceToBottom: 24,
            isSettling: false,
            isUserScrolling: true,
            isJumpingToBottom: false))
    }

    @Test func explicitJumpReachingBottomReengagesFollowing() {
        #expect(TranscriptScrollFollowPolicy.following(
            current: false,
            distanceToBottom: 0,
            isSettling: false,
            isUserScrolling: false,
            isJumpingToBottom: true))
    }

    /// Chunk hydration collapsing over-estimated placeholders shrinks the content under a
    /// reader parked in history; the measured distance to the bottom can then cross the
    /// follow threshold with no user input. That layout churn must not re-arm following —
    /// otherwise the next streamed delta yanks the reader to the end of the transcript.
    @Test func contentShrinkingToBottomWithoutUserScrollCannotReengageFollowing() {
        #expect(!TranscriptScrollFollowPolicy.following(
            current: false,
            distanceToBottom: 10,
            isSettling: false,
            isUserScrolling: false,
            isJumpingToBottom: false))
    }

    @Test func followingHeldAtBottomSurvivesGeometryNoise() {
        #expect(TranscriptScrollFollowPolicy.following(
            current: true,
            distanceToBottom: 0,
            isSettling: false,
            isUserScrolling: false,
            isJumpingToBottom: false))
    }

    @Test func staleDecelerationCannotUndoExplicitJump() {
        #expect(TranscriptScrollFollowPolicy.following(
            current: true,
            distanceToBottom: 500,
            isSettling: false,
            isUserScrolling: true,
            isJumpingToBottom: true))
    }
}
