import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaWorkspaces

typealias GoldenGateMode = WorkspaceGateMode

/// The gate core moved into the SDK without changing a plan byte (C1 W3): every golden scenario
/// renders exactly the text the pre-move code rendered.
@Suite("Kernel gate golden (C1 W3)")
struct GateGoldenTests {
    @Test func everyScenarioRendersThePreMoveText() async {
        let text = await GateGolden.text { prefix, mode in
            HydrangeaGateCoordinator(scratchNamePrefix: prefix, mode: mode)
        }
        let golden = GateGoldenText.v1 + "\n"
        if text != golden {
            let got = text.split(separator: "\n", omittingEmptySubsequences: false)
            let want = golden.split(separator: "\n", omittingEmptySubsequences: false)
            let first = zip(got, want).enumerated().first { $0.element.0 != $0.element.1 }?.offset
                ?? min(got.count, want.count)
            Issue.record("""
                golden differs at line \(first + 1):
                  got:  \(first < got.count ? String(got[first]) : "<end>")
                  want: \(first < want.count ? String(want[first]) : "<end>")
                """)
        }
        #expect(text == golden)
    }

    /// The host-naming initializer projects exactly what the explicit one does.
    @Test func namingInitializerMatchesTheGolden() async {
        let naming = WorkspaceNaming(prefix: "ws", channelSuffix: "", nonReleaseSuffixes: [])
        #expect(naming.scratchNamePrefix == GateGolden.scratchPrefix)
        let text = await GateGolden.text { _, mode in
            HydrangeaGateCoordinator(naming: naming, policy: {
                var policy = WorkspacePolicy()
                policy.gate.mode = mode()
                return policy
            })
        }
        #expect(text == GateGoldenText.v1 + "\n")
    }
}
