import Foundation
import Testing

@testable import NucleicApp
@testable import NucleicCore

/// The Settings pickers that drive `AppStore.sweepIdleContainers`. Two things are worth pinning:
/// that "Never" really reaches the core as `nil` (the whole opt-out hinges on it), and that each
/// picker's fallback case matches the interval the core already defaults to — otherwise merely
/// opening the Sandbox pane would silently change the sweep's behavior.
@Suite("Container retention policies")
struct ContainerRetentionPolicyTests {
    @Test func neverResolvesToNoInterval() {
        #expect(ContainerCloneRetentionPolicy.never.interval == nil)
        #expect(ScratchContainerRetentionPolicy.never.interval == nil)
    }

    @Test func everyOtherCaseResolvesToItsRawSeconds() {
        for policy in ContainerCloneRetentionPolicy.allCases where policy != .never {
            #expect(policy.interval == TimeInterval(policy.rawValue))
        }
        for policy in ScratchContainerRetentionPolicy.allCases where policy != .never {
            #expect(policy.interval == TimeInterval(policy.rawValue))
        }
    }

    /// The pickers' defaults have to agree with the core's, or the first `pushDefaults()` — which
    /// runs on `.onAppear`, before the user touches anything — would move the sweep off its
    /// documented default just because the pane was opened.
    @MainActor @Test func fallbacksMatchTheCoreDefaults() {
        #expect(
            ContainerCloneRetentionPolicy.fallback.interval
                == AppStore.defaultContainerCloneRetentionInterval)
        #expect(
            ScratchContainerRetentionPolicy.fallback.interval
                == AppStore.defaultScratchContainerRetentionInterval)
    }

    /// Scratch boxes are throwaway build trees; a chat's own sandbox carries the agent's installed
    /// state. Keeping the scratch clock the shorter of the two is the point of having two knobs.
    @Test func scratchDefaultIsShorterThanTheSandboxDefault() throws {
        let scratch = try #require(ScratchContainerRetentionPolicy.fallback.interval)
        let clone = try #require(ContainerCloneRetentionPolicy.fallback.interval)
        #expect(scratch < clone)
    }

    /// `.never` must stay 0: the stored value is the raw seconds, and `stored` distinguishes "no
    /// key yet" (use the fallback) from a real stored 0 by key presence alone.
    @Test func neverIsStoredAsZero() {
        #expect(ContainerCloneRetentionPolicy.never.rawValue == 0)
        #expect(ScratchContainerRetentionPolicy.never.rawValue == 0)
    }
}
