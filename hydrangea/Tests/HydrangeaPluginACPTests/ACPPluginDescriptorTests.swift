import Foundation
import Testing

import HydrangeaProtocol
import HydrangeaRuntime

@testable import HydrangeaPluginACP

/// The ACP plugin's manifest and its handshake, prompt and permission rendering (A2 P9c). One plugin
/// serves the six ACP ids (Antigravity joined in December 2026). Placement is a property of the
/// host-side agent profiles (`supportsContainerizedRuns`; only Antigravity sets it among the
/// built-ins) and is pinned in `ACPHostDataTests`.
@Suite struct ACPPluginDescriptorTests {
    @Test func permissionOutcomeNeverSelectsAllowAlways() {
        let options: [JSONValue] = [
            .object(["optionId": .string("a1"), "kind": .string("allow_always")]),
            .object(["optionId": .string("a0"), "kind": .string("allow_once")]),
            .object(["optionId": .string("r0"), "kind": .string("reject_once")]),
        ]
        #expect(ACPDecisionMapping.permissionOutcome(for: .allowAlways(.session), options: options)
            == .object(["outcome": .string("selected"), "optionId": .string("a0")]))
        #expect(ACPDecisionMapping.permissionOutcome(for: .cancelRun, options: options)
            == .object(["outcome": .string("cancelled")]))
    }
}
