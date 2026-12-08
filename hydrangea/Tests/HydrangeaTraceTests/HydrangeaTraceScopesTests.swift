import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// Every row of §3.6's two scope tables.
@Suite struct HydrangeaTraceScopesTests {
    private let container = HydrangeaTraceLayout(
        environmentKind: .container, worktree: "/work/wt", gitDir: "/repo/.git",
        sharedMounts: ["/home/agent", "/mnt/extra"],
        hostServices: ["192.168.64.1:7777", "[fd00::1]:9000"],
        privateSubnets: ["198.51.100.0/24"])

    @Test(arguments: [
        ("/work/wt/src/a.swift", HydrangeaTraceFileWrite.Scope.worktree),
        ("/work/wt", .worktree),
        ("/work/wtx/a", .containerLocal),
        ("/repo/.git/refs/heads/main", .gitDir),
        ("/home/agent/.config/x", .sharedMount),
        ("/mnt/extra/f", .sharedMount),
        ("/tmp/scratch", .containerLocal),
        ("relative/path", .unknown),
    ])
    func fileScopes(path: String, scope: HydrangeaTraceFileWrite.Scope) {
        #expect(HydrangeaTraceScopes.fileScope(path: path, layout: container) == scope)
    }

}
