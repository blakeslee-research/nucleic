import Testing

@testable import NucleicApp

@Suite("Transcript scroll following")
struct TranscriptScrollFollowPolicyTests {
    @Test func streamedContentGrowthCannotDisengageFollowing() {
        #expect(TranscriptScrollFollowPolicy.following(
            current: true,
            distanceToBottom: 240,
            isSettling: false,
            isUserScrolling: false,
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

}
