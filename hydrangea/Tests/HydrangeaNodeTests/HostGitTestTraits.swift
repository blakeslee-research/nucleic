import Foundation
import Testing

@testable import HydrangeaCore

/// Seam T4 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.7 and 5.3 E): runs `function` inside
/// `HostGitHardening.$testLocalTransport.withValue(true)`, so this target's suites keep their local remotes. Task-local,
/// never process-wide: a test outside the trait still sees `file` refused.
struct LocalGitTransportTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        #if DEBUG
        try await HostGitHardening.$testLocalTransport.withValue(true) {
            try await function()
        }
        #else
        try await function()
        #endif
    }
}

extension Trait where Self == LocalGitTransportTrait {
    static var localGitTransport: Self { Self() }
}
