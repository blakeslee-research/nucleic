import Foundation
import HydrangeaProtocol
import Testing

import HydrangeaRuntime

/// The lease's additive fields (platform plan A2, P5): every one defaults, so a host that fills none
/// of them (the fake host) is unchanged, and the new value types are plain data.
@Suite struct ToolEndpointLeaseTests {
    @Test func workspaceLaunchCarriesOnlyLiteralEnvAndSaysWhetherSecretsExist() {
        let bare = WorkspaceServerLaunch(command: "server")
        #expect(bare.args.isEmpty && bare.cwd == nil && bare.env.isEmpty && !bare.secretsPresent)
        let secretive = WorkspaceServerLaunch(
            command: "server", args: ["--go"], cwd: "/w", env: ["PLAIN": "visible"], secretsPresent: true)
        #expect(secretive.env == ["PLAIN": "visible"])
        #expect(secretive.secretsPresent)
        #expect(secretive != bare)
    }
}
