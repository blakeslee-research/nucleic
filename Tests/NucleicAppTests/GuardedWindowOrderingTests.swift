import AppKit
import Testing

@testable import NucleicApp

/// Containment tests for ``GuardedWindowOrdering`` — the guard that keeps the macOS 27 beta's
/// ViewBridge `NSInternalInconsistencyException` from unwinding out of an AppKit ordering call.
///
/// Note what "the test passed" means here: an `NSException` that escaped `perform` would be an
/// uncaught ObjC exception and would kill the test process outright, so *reaching the assertion at
/// all* is the containment check. The `#expect`s cover the rest — the return value and the retry.
@MainActor
@Suite("Guarded window ordering")
struct GuardedWindowOrderingTests {
    /// Call counter for the bodies below. Main-actor-isolated (so it's `Sendable` enough to capture
    /// in the guard's escaping body) and a reference type, so the deferred retry increments the
    /// same instance the test reads.
    @MainActor
    private final class Counter {
        var calls = 0
    }

    private static func raise() {
        NSException(
            name: .internalInconsistencyException,
            reason: "notified of <_NSPopoverWindow> but expected (null)",
            userInfo: nil
        ).raise()
    }

    /// Long enough for the guard's 0.1 s deferred retry to land. Awaiting from a `@MainActor` test
    /// suspends the test's main-actor job, which is what lets the queued retry run.
    private static func waitForRetry() async throws {
        try await Task.sleep(for: .milliseconds(400))
    }

    @Test func nonThrowingBodyRunsOnceAndReportsSuccess() {
        let counter = Counter()
        let ok = GuardedWindowOrdering.perform("noop") { counter.calls += 1 }
        #expect(ok)
        #expect(counter.calls == 1)
    }

    /// The crash this whole file exists for: the raise must not propagate to the caller's frame.
    @Test func raisingBodyIsContainedAndReportsFailure() {
        let counter = Counter()
        let ok = GuardedWindowOrdering.perform("throws", retriesLeft: 0) {
            counter.calls += 1
            Self.raise()
        }
        #expect(!ok)
        #expect(counter.calls == 1)
    }

    /// A throw leaves AppKit's ordering half-done, so the guard tries once more on a later run-loop
    /// turn — by then the broken ViewBridge service has torn itself down and the window comes up.
    @Test func failureIsRetriedOnce() async throws {
        let counter = Counter()
        GuardedWindowOrdering.perform("throws") {
            counter.calls += 1
            Self.raise()
        }
        #expect(counter.calls == 1)  // the retry is deferred, not immediate
        try await Self.waitForRetry()
        #expect(counter.calls == 2)
    }

    /// The retry budget is spent, not renewed: a body that always throws must stop after the one
    /// extra attempt rather than re-arming itself every turn.
    @Test func retryIsNotUnbounded() async throws {
        let counter = Counter()
        GuardedWindowOrdering.perform("always throws") {
            counter.calls += 1
            Self.raise()
        }
        try await Self.waitForRetry()
        try await Self.waitForRetry()
        #expect(counter.calls == 2)
    }

    /// A retry that succeeds is not retried again — the second attempt is the last word either way.
    @Test func retryThatSucceedsStops() async throws {
        let counter = Counter()
        GuardedWindowOrdering.perform("throws once") {
            counter.calls += 1
            if counter.calls == 1 { Self.raise() }
        }
        try await Self.waitForRetry()
        #expect(counter.calls == 2)
        try await Self.waitForRetry()
        #expect(counter.calls == 2)
    }
}
